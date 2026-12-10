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
# scan-webroot-strays.sh: find backup copies, dumps and archives left in a
# Drupal web root.
#
# Purpose:      "settings.php.bak", "index.php.broken-2026", "dump.sql.gz",
#               "site.tar.xz", "page.html~", ".settings.php.swp": every one
#               of these is a file someone meant to delete, and any of them
#               can be downloaded the day a server rule stops blocking it.
#               Run it after every update (safe-weekly-update.sh runs it as
#               its last step) and deploy; it lists them so you can move
#               them out.
# Requirements: bash, GNU find, grep with -P (PCRE), sudo (to see files the
#               web server owns).
# Tested on:    Debian 13.
# Set the values in the settings block, or in /etc/astrolabe/
# scan-webroot-strays.conf (see "Config file" below), before use.
#
# Usage:        scan-webroot-strays.sh [WEBROOT]
# Exit status:  0 clean, 1 strays found, 2 the web root is missing, not a
#               directory, or a symlink to somewhere else.
#
# Not reported (expected, not strays):
#   - sites/default/files/css|js/*.gz   Drupal's pre-gzipped aggregates
#   - */tests/*                   fixtures shipped with core/contrib
#
# Matching ignores case (DUMP.SQL, Backup.TAR.GZ count too). A suffix after
# the backup extension counts (settings.php.bak-2026, index.php.broken-2026,
# dump.sql.gz) unless the name ends in a static-asset extension:
# webform.element.details.save.js is a real file. Keep the extension list
# in step with the web server rule that blocks these names.

set -Eeuo pipefail

# ---- Settings -------------------------------------------------------------
WEBROOT_DEFAULT=/var/www/example/web
BACKUPS=/var/backups/example     # named in the warning: where strays belong
ALERT_MAIL=""                    # optional: mail a failed directory check
                                 # (body on stdin, subject in $1)
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
# Your values go in /etc/astrolabe/scan-webroot-strays.conf (SCRIPTS_CONFIG_DIR changes
# the folder), in the same NAME=value form as the settings above, which
# it overrides. It is read as bash, so the script refuses it unless root
# owns it and nobody else can write it.
SCRIPTS_CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/scan-webroot-strays.conf"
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

WEBROOT="${1:-$WEBROOT_DEFAULT}"
check_dirs "$WEBROOT" || dir_check_failed scan-webroot-strays

ASSET='(?:js|mjs|css|map|svg|png|jpe?g|gif|webp|avif|ico|woff2?|ttf|otf|eot|json|txt|md|html?|twig|yml)'
# Backup, dump and archive extensions. tar.gz, tar.bz2 and tar.xz are
# caught as "tar" with a suffix, and listed for the reader.
STRAY='bak|orig|old|save|broken|sql|gz|tgz|zip|tar|tar\.gz|tar\.bz2|tar\.xz|7z|rar|swp|swo'
PATTERN="(?i)(\.php\.(?!${ASSET}\$)[^/]+|\.(?:${STRAY})([.-](?!${ASSET}\$)[^/]*)?|~)\$"

mapfile -t strays < <(
  sudo find "$WEBROOT" -type f \
    -not -path '*/tests/*' \
    -not -regex '.*/sites/default/files/\(css\|js\)/\(css\|js\)_[^/]*\.gz' \
    2>/dev/null | grep -P "$PATTERN" | sort
)

if [ "${#strays[@]}" -eq 0 ]; then
  echo "Web root scan: no stray backup, dump or archive files in $WEBROOT."
  exit 0
fi

echo
echo "!!! WARNING: ${#strays[@]} stray backup/dump/archive file(s) in the web root !!!"
echo "!!! Move them to $BACKUPS (or delete them). Never keep them under $WEBROOT."
echo
for f in "${strays[@]}"; do
  printf '    %s\n' "$f"
done
echo
exit 1
