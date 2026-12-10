#!/bin/bash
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
# url-check.sh: check that every page still answers the way it should,
# that an old hostname still redirects, and that drush still boots.
#
# Purpose:      A quick before-and-after test for moves, changes and
#               upgrades. List each page with the HTTP status it should
#               give (200, 301, 403, 404 ...) and run this before and after.
#               It asks this server directly (curl --resolve), not DNS.
# Requirements: bash, curl; drush in the site's vendor/bin for the drush check.
# Tested on:    Debian 13.
# Set the values in the settings block, or in /etc/astrolabe/
# url-check.conf (see "Config file" below), before use.
#
# Usage:        url-check.sh
#               EXPECT_FILE has one "STATUS PATH" per line, for example
#                   200 /
#                   301 /old-page
#                   404 /no-such-page
# Exit status:  0 all as expected, 1 one or more differ.

# ---- Settings -------------------------------------------------------------
HOST=example.com                       # the site, asked on this server
LOCAL_IP=127.0.0.1
EXPECT_FILE="$(dirname "$0")/expect.txt"
OLD_HOST=""                            # e.g. old.example.com: OLD_PATH there must
OLD_PATH=/                             #   answer 301; empty = skip this check
SITE=""                                # Drupal project root: drush must bootstrap;
                                       #   empty = skip this check
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
# Your values go in /etc/astrolabe/url-check.conf (SCRIPTS_CONFIG_DIR changes
# the folder), in the same NAME=value form as the settings above, which
# it overrides. It is read as bash, so the script refuses it unless root
# owns it and nobody else can write it.
SCRIPTS_CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/url-check.conf"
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

fail=0; n=0; checks=""
while read -r code path; do
  n=$((n+1))
  got=$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 --resolve "$HOST:443:$LOCAL_IP" "https://$HOST$path")
  [ "$got" = "$code" ] || { echo "FAIL $path expected $code got $got"; fail=1; }
done < "$EXPECT_FILE"
if [ -n "$OLD_HOST" ]; then
  old=$(curl -s -o /dev/null -w '%{http_code}' --resolve "$OLD_HOST:443:$LOCAL_IP" "https://$OLD_HOST$OLD_PATH")
  [ "$old" = 301 ] || { echo "FAIL old host $OLD_PATH got $old"; fail=1; }
  checks+=" + old-host 301"
fi
if [ -n "$SITE" ]; then
  (cd "$SITE" && vendor/bin/drush status --field=bootstrap 2>/dev/null | grep -q Successful) || { echo "FAIL drush bootstrap"; fail=1; }
  checks+=" + drush"
fi
[ $fail = 0 ] && echo "check ok: $n URLs$checks" || exit 1
