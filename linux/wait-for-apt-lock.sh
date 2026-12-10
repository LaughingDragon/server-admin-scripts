#!/bin/sh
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
# wait-for-apt-lock.sh: wait until no other program holds the apt/dpkg locks.
#
# Purpose:      Run before an unattended upgrade (as root, for example as
#               ExecStartPre=+ of the update's systemd service) so the job
#               waits for unattended-upgrades or a cloud agent's package
#               inventory to release the locks, instead of failing with
#               "Could not get lock".
# Requirements: Debian or Ubuntu, root, fuser (package psmisc).
# Tested on:    Debian 13.
# No site values: the two limits below are the only settings. They can
# also be set in /etc/astrolabe/wait-for-apt-lock.conf (owned by root,
# writable only by root).
#
# Usage:        wait-for-apt-lock.sh
# Exit status:  0 when the locks are free, 1 if they are still held after
#               TRIES x SLEEP_SECONDS (15 minutes).

# ---- Settings -------------------------------------------------------------
TRIES=90            # look this many times ...
SLEEP_SECONDS=10    # ... this far apart
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/wait-for-apt-lock.conf"
if [ -f "$CONF" ] && [ ! -L "$CONF" ]; then
  if [ "$(stat -c %u "$CONF")" = 0 ] && [ $(( 0$(stat -c %a "$CONF") & 022 )) -eq 0 ]; then
    # shellcheck source=/dev/null
    . "$CONF"
  else
    echo "config: $CONF must belong to root and be writable only by root; ignored" >&2
  fi
fi
# ---------------------------------------------------------------------------

for i in $(seq 1 "$TRIES"); do
  fuser -s /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock \
    /var/lib/apt/lists/lock /var/cache/apt/archives/lock 2>/dev/null || exit 0
  [ "$i" -eq 1 ] && echo "apt/dpkg lock held by another process; waiting"
  sleep "$SLEEP_SECONDS"
done
echo "apt/dpkg still locked after $((TRIES * SLEEP_SECONDS / 60)) minutes; not starting the update"
exit 1
