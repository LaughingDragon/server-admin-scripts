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
# drush-config-export.sh: export Drupal configuration when the web server
# may read config/sync but must not write it.
#
# Purpose:      A good hardening step is to make the config export folder
#               readable by the web server but owned by your admin account
#               (folders 750, files 640), so a compromised PHP process cannot
#               plant configuration for the next import. The catch: "drush
#               cex" run as the web server can then no longer write there.
#               This exports as the web server into a private temporary
#               folder and copies the result into place as you, deleting
#               files for configuration that no longer exists.
# Requirements: bash, drush in the site's vendor/bin, rsync, sudo rights to
#               run commands as the web server user.
# Tested on:    Debian 13.
# Set the values in the settings block, or in /etc/astrolabe/
# drush-config-export.conf (see "Config file" below), before use.
#
# Usage:        drush-config-export.sh      (run as the admin account)
# Exit status:  0 exported, 2 directory check failed (nothing exported),
#               anything else: the failing command's status.
#
# Before exporting, SITE and SYNC_DIR must be real directories at the
# configured paths (no symlink pointing elsewhere) and SYNC_DIR writable.
set -Eeuo pipefail

# ---- Settings -------------------------------------------------------------
SITE=/var/www/example              # the Drupal project root (holds vendor/)
SYNC_DIR=/var/www/example/config/sync   # the config export folder
WEB_USER=www-data                  # the web server account
WEB_GROUP=www-data
ALERT_MAIL=""                      # optional: mail a failed directory check
                                   # (body on stdin, subject in $1)
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
# Your values go in /etc/astrolabe/drush-config-export.conf (SCRIPTS_CONFIG_DIR changes
# the folder), in the same NAME=value form as the settings above, which
# it overrides. It is read as bash, so the script refuses it unless root
# owns it and nobody else can write it.
SCRIPTS_CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/drush-config-export.conf"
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

check_dirs "$SITE" "$SYNC_DIR:w" || dir_check_failed drush-config-export

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
chgrp "$WEB_GROUP" "$tmp"
chmod 2770 "$tmp"
sudo -u "$WEB_USER" "$SITE/vendor/bin/drush" --root="$SITE" config:export --destination="$tmp" -y
rsync -rc --delete --itemize-changes --exclude=.htaccess --exclude=README.txt --chmod=D750,F640 "$tmp/" "$SYNC_DIR/"
chgrp -R "$WEB_GROUP" "$SYNC_DIR"
sudo -u "$WEB_USER" "$SITE/vendor/bin/drush" --root="$SITE" config:status
