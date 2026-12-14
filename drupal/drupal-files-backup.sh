#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Liam P. Ward
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program in the file LICENSE.  If not, see
# <https://www.gnu.org/licenses/>.
#
# drupal-files-backup.sh: back up a Drupal site's uploaded files, without
# the parts Drupal rebuilds by itself.
#
# Purpose:      The public and private files folders hold what people
#               uploaded, and also a lot that Drupal regenerates on demand:
#               image style derivatives, CSS/JS aggregates and the compiled
#               Twig cache. Leaving those out makes the archive a fraction
#               of the size with nothing lost. The archive is checked before
#               it gets its final name, so a half-written file never looks
#               like a backup. A weekly or hand-run backup written as
#               BACKUPS/files-update-*.tgz is then sent offsite.
# Requirements: bash, tar, gzip, sudo (to read files the web server owns),
#               offsite-backup.sh for the offsite copy.
# Tested on:    Debian 13.
# Set the values in the settings block, or in /etc/astrolabe/
# drupal-files-backup.conf (see "Config file" below), before use.
#
# Usage:        drupal-files-backup.sh DEST.tgz
#               drupal-files-backup.sh -     write the archive to standard
#                                            output instead (nothing on disk;
#                                            for streaming it offsite)
#               Run as the admin account; uses sudo to read files the web
#               server owns. The archive is written 600.
# Exit status:  0 written (and uploaded, for BACKUPS/files-update-*.tgz),
#               2 directory check failed (nothing written),
#               3 archive written but the offsite upload failed,
#               anything else: the archive could not be written.
# Restore:      sudo tar -xzpf DEST.tgz -C /   (then drush cr; derivatives regenerate)
#
# Before writing, the files folders must be real directories at the
# configured paths (no symlink pointing elsewhere) and DEST's folder must
# be a real, writable directory; otherwise nothing is written.
set -Eeuo pipefail

# ---- Settings -------------------------------------------------------------
PUBLIC_FILES=/var/www/example/web/sites/default/files
PRIVATE_FILES=/var/www/example-private      # empty if the site has none
BACKUPS=/var/backups/example                # files-update-*.tgz here go offsite
OFFSITE=/usr/local/sbin/offsite-backup.sh
ALERT_MAIL=""                               # optional: mail a failed directory check
                                            # (body on stdin, subject in $1)
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
# Your values go in /etc/astrolabe/drupal-files-backup.conf (SCRIPTS_CONFIG_DIR changes
# the folder), in the same NAME=value form as the settings above, which
# it overrides. It is read as bash, so the script refuses it unless root
# owns it and nobody else can write it.
SCRIPTS_CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/drupal-files-backup.conf"
if [ -e "$SCRIPTS_CONF" ] || [ -L "$SCRIPTS_CONF" ]; then
  if [ -L "$SCRIPTS_CONF" ] || [ ! -f "$SCRIPTS_CONF" ] || [ ! -r "$SCRIPTS_CONF" ]; then
    echo "config: $SCRIPTS_CONF is not a regular file this account can read" >&2
    exit 2
  fi
  read -r conf_owner conf_mode < <(stat -c '%u %a' "$SCRIPTS_CONF")
  if [ "$conf_owner" != 0 ] || (( 8#$conf_mode & 8#022 )); then
    echo "config: $SCRIPTS_CONF must belong to root and be writable only by root" >&2
    exit 2
  fi
  # Read here at the top level, not inside a function, so "declare -A"
  # in the file sets this script's own variables.
  # shellcheck source=/dev/null
  . "$SCRIPTS_CONF"
fi
# ---------------------------------------------------------------------------

# check_dirs SPEC...: each SPEC is a directory, with ":w" on the end when
# this script writes there. Each must be an absolute path that exists, is
# a real directory and resolves (realpath) to itself, so a symlink cannot
# send the script somewhere else; ":w" ones must also be writable (tested
# through CHECK_AS, e.g. (sudo), when the writes go through sudo). Every
# problem is collected in DIR_PROBLEMS; returns 1 if there is any.
CHECK_AS=()
check_dirs() {
  local spec path want real
  DIR_PROBLEMS=""
  for spec in "$@"; do
    path=${spec%:w}
    want=$path
    [ "$path" = / ] || want=${path%/}
    if [[ $path != /* ]]; then
      DIR_PROBLEMS+="not an absolute path: '$path'"$'\n'; continue
    fi
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
      DIR_PROBLEMS+="missing: $path"$'\n'; continue
    fi
    if [ ! -d "$path" ]; then
      DIR_PROBLEMS+="not a directory: $path"$'\n'; continue
    fi
    real=$(realpath -e -- "$path" 2>/dev/null || echo '(unresolvable)')
    if [ "$real" != "$want" ]; then
      DIR_PROBLEMS+="resolves elsewhere: $path -> $real"$'\n'; continue
    fi
    if [ "$spec" != "$path" ] && ! "${CHECK_AS[@]}" test -w "$path"; then
      DIR_PROBLEMS+="not writable: $path"$'\n'
    fi
  done
  [ -z "$DIR_PROBLEMS" ]
}
# dir_check_failed TAG: print and log the problems, mail them through
# ALERT_MAIL if it is set, and stop with exit 2 before anything changed.
dir_check_failed() {
  local msg
  msg="$1: directory check failed on $(uname -n); nothing was changed.
${DIR_PROBLEMS}"
  printf '%s\n' "$msg"
  logger -t "$1" -p user.err "directory check failed: $(printf '%s' "$DIR_PROBLEMS" | tr '\n' ';')" 2>/dev/null || true
  if [ -n "${ALERT_MAIL:-}" ]; then
    printf '%s\n' "$msg" | "$ALERT_MAIL" "$1: directory check FAILED" >/dev/null 2>&1 \
      || echo "$1: the alert mail could not be sent" >&2
  fi
  exit 2
}

dest=${1:?usage: drupal-files-backup.sh DEST.tgz}
dest_dir=$(dirname -- "$dest")
[[ $dest_dir == /* ]] || dest_dir="$PWD/${dest_dir#./}"
dest_dir=${dest_dir%/.}
if [ "$dest" = - ]; then
  check_dirs "$PUBLIC_FILES" ${PRIVATE_FILES:+"$PRIVATE_FILES"} || dir_check_failed drupal-files-backup >&2
else
  check_dirs "$PUBLIC_FILES" ${PRIVATE_FILES:+"$PRIVATE_FILES"} "$dest_dir:w" \
    || dir_check_failed drupal-files-backup
fi

PUB=${PUBLIC_FILES#/}
paths=("$PUB")
excludes=(--exclude="$PUB/php" --exclude="$PUB/styles" --exclude="$PUB/css" --exclude="$PUB/js")
if [ -n "$PRIVATE_FILES" ]; then
  PRIV=${PRIVATE_FILES#/}
  paths+=("$PRIV")
  excludes+=(--exclude="$PRIV/styles")
fi
# Streaming: the archive goes to standard output and nothing is written.
if [ "$dest" = - ]; then
  sudo tar -C / -czpf - "${excludes[@]}" "${paths[@]}"
  exit 0
fi

tmp="$dest.part"
( umask 077; : > "$tmp" )
# sudo reads the files; the redirect runs as you on purpose, so the
# archive belongs to you (mode 600), not to root.
# shellcheck disable=SC2024
sudo tar -C / -czpf - "${excludes[@]}" "${paths[@]}" > "$tmp"
gzip -t "$tmp"
mv "$tmp" "$dest"
chmod 600 "$dest"
echo "wrote $dest ($(du -h "$dest" | cut -f1), $(tar -tzf "$dest" | grep -vc '/$') files)"
# A weekly or hand-run backup at the top of BACKUPS (files-update-*.tgz)
# goes to the bucket and is verified; only the newest few stay local.
# Copies inside a pre-*/ change backup are uploaded by
# "offsite-backup.sh directive". Exit 3 = archive written, upload failed.
case $(readlink -f "$dest") in
  "$BACKUPS"/files-update-*.tgz)
    "$OFFSITE" put files "$dest" || { echo "offsite upload FAILED; $dest kept locally"; exit 3; } ;;
esac
