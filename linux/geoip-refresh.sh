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
# geoip-refresh.sh: keep the free monthly DB-IP "IP to City Lite"
# database (MMDB, CC BY 4.0) current, safely.
#
# Purpose:      DB-IP publishes one release a month. Run this weekly (the
#               weekly update does): a new release is picked up on the
#               first run after it appears and the other runs do nothing.
#               The installed file is only replaced by one that downloaded,
#               decompressed and parsed as a City database with an answer
#               for a known address; on any failure the old file stays and
#               this exits non-zero with the reason.
# Requirements: bash, curl, gzip, php, a composer-managed Drupal site whose
#               vendor/ has maxmind-db/reader (any site that reads the file
#               does), sudo (to install the file as FILE_OWNER).
#               Attribution: DB-IP's licence asks you to credit db-ip.com
#               wherever you show its data.
# Tested on:    Debian 13.
# Set the values in the settings block, or in /etc/astrolabe/
# geoip-refresh.conf (see "Config file" below), before use.
#
# Usage:        geoip-refresh.sh            fetch this month's release if not installed
#               geoip-refresh.sh --dry-run  say what would happen, change nothing
# Exit status:  0 installed or already current, 1 download or check failed,
#               2 directory check failed (nothing changed).
#
# File: DIR/dbip-city-lite.mmdb, FILE_OWNER:FILE_GROUP 640 in a
# FILE_OWNER:FILE_GROUP 750 directory (create it once): the web server
# can read it but not change it. The installed release month is kept
# beside it in "release".

set -Eeuo pipefail

# ---- Settings -------------------------------------------------------------
SITE=/var/www/example              # Drupal project root (vendor/autoload.php)
DIR=/var/lib/geoip                 # where the database lives
FILE_OWNER=root                    # owner and group of the installed file:
FILE_GROUP=www-data                #   the web server reads it, cannot change it
WEB_USER=www-data                  # reads the installed release stamp
TEST_IP=192.0.2.1                  # set this to a public address you know
                                   # resolves to a country: the check needs an
                                   # answer (192.0.2.1 is a documentation
                                   # address and resolves to none)
ALERT_MAIL=""                      # optional: mail a failed directory check
                                   # (body on stdin, subject in $1)
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
# Your values go in /etc/astrolabe/geoip-refresh.conf (SCRIPTS_CONFIG_DIR changes
# the folder), in the same NAME=value form as the settings above, which
# it overrides. It is read as bash, so the script refuses it unless root
# owns it and nobody else can write it.
SCRIPTS_CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/geoip-refresh.conf"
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

CHECK_AS=(sudo)   # DIR is written through sudo
check_dirs "$SITE" "$DIR:w" || dir_check_failed geoip-refresh

MONTH=$(date +%Y-%m)
URL="https://download.db-ip.com/free/dbip-city-lite-$MONTH.mmdb.gz"
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

DB="$DIR/dbip-city-lite.mmdb"
STAMP="$DIR/release"

installed=$(sudo -u "$WEB_USER" cat "$STAMP" 2>/dev/null || echo none)
if [ "$installed" = "$MONTH" ]; then
  echo "DB-IP $MONTH is already installed; nothing to do."
  exit 0
fi
echo "Installed release: $installed. Current release: $MONTH."

if [ "$DRY" -eq 1 ]; then
  code=$(curl -sS -o /dev/null -I -w '%{http_code}' "$URL" || true)
  echo "(dry run) would download $URL (HEAD answered $code) and replace $DB if it parses"
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

curl -sS -f --max-time 600 -o "$tmp/db.mmdb.gz" "$URL" \
  || { echo "Download failed; kept the $installed file."; exit 1; }
gunzip -t "$tmp/db.mmdb.gz" \
  || { echo "Download is not valid gzip; kept the $installed file."; exit 1; }
gunzip "$tmp/db.mmdb.gz"

# Parse check: a City database that answers for a well-known address.
# PHP code in single quotes on purpose; its inputs come in as arguments.
# shellcheck disable=SC2016
php -r '
  require $argv[1] . "/vendor/autoload.php";
  $r = new MaxMind\Db\Reader($argv[2]);
  $type = $r->metadata()->databaseType;
  $rec = $r->get($argv[3]);
  if (stripos($type, "City") === FALSE || empty($rec["country"]["iso_code"])) {
    fwrite(STDERR, "unexpected database: $type\n");
    exit(1);
  }
  echo "parsed: $type, built ", date("Y-m-d", $r->metadata()->buildEpoch), "\n";
' "$SITE" "$tmp/db.mmdb" "$TEST_IP" \
  || { echo "Download did not parse; kept the $installed file."; exit 1; }

# Install beside the old file, then rename over it, so a reader never
# sees a half-written database.
sudo install -o "$FILE_OWNER" -g "$FILE_GROUP" -m 640 "$tmp/db.mmdb" "$DB.new"
sudo mv -f "$DB.new" "$DB"
echo "$MONTH" | sudo install -o "$FILE_OWNER" -g "$FILE_GROUP" -m 640 /dev/stdin "$STAMP"
echo "Installed DB-IP $MONTH at $DB."
