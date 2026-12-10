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
# apt-listbugs-hook.sh: run apt-listbugs before every install and log what it held.
#
# Purpose:      apt-listbugs stops an install when a package about to go in
#               has an open critical or grave bug in Debian's bug tracker.
#               With no terminal (unattended upgrades, scripts) it pins each
#               such package into PREF and stops that run; the next run
#               skips the pinned version, and apt-listbugs' own daily timer
#               removes a pin once the bug is fixed. This runs apt-listbugs
#               exactly as Debian's hook does and logs every check and every
#               hold to LOG and to syslog, where you will actually see it.
# Requirements: Debian, apt-listbugs, root.
# Tested on:    Debian 13.
# Set the values in the settings block, or in /etc/astrolabe/
# apt-listbugs-hook.conf (owned by root, writable only by root), before use.
#
# Install:      Point apt's Pre-Install-Pkgs hook at this script instead of
#               apt-listbugs, in a file such as /etc/apt/apt.conf.d/10apt-listbugs.
#               All four lines are needed: apt-listbugs reads the package list
#               in apt's version 3 format from file descriptor 20.
#                   DPkg::Pre-Install-Pkgs {"/usr/local/sbin/apt-listbugs-hook.sh apt";};
#                   DPkg::Tools::Options::/usr/local/sbin/apt-listbugs-hook.sh "";
#                   DPkg::Tools::Options::/usr/local/sbin/apt-listbugs-hook.sh::Version "3";
#                   DPkg::Tools::Options::/usr/local/sbin/apt-listbugs-hook.sh::InfoFD "20";
#                   AptListbugs::Severities "critical,grave";
# Exit status:  apt-listbugs' own (non-zero stops the install).

# ---- Settings -------------------------------------------------------------
PREF=/etc/apt/preferences.d/apt-listbugs
LOG=/var/log/apt-listbugs-hook.log
LOG_TAG=apt-listbugs-hook
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/apt-listbugs-hook.conf"
if [ -f "$CONF" ] && [ ! -L "$CONF" ]; then
  if [ "$(stat -c %u "$CONF")" = 0 ] && [ $(( 0$(stat -c %a "$CONF") & 022 )) -eq 0 ]; then
    # shellcheck source=/dev/null
    . "$CONF"
  else
    echo "config: $CONF must belong to root and be writable only by root; ignored" >&2
  fi
fi
# ---------------------------------------------------------------------------

# cat, not a redirect: a missing PREF must hash as empty, not fail.
# shellcheck disable=SC2002
before=$(cat "$PREF" 2>/dev/null | md5sum)
/usr/bin/apt-listbugs "$@"
rc=$?
if [ "$rc" -eq 0 ]; then
  echo "$(date -Is) checked: no open critical/grave bug in the versions about to install (rc 0)" >> "$LOG"
fi
if [ "$rc" -ne 0 ]; then
  pins=$(grep -h '^Package:' "$PREF" 2>/dev/null | sed 's/^Package: *//' | tr '\n' ' ')
  changed=no
  # shellcheck disable=SC2002
  [ "$(cat "$PREF" 2>/dev/null | md5sum)" != "$before" ] && changed=yes
  msg="HELD: apt-listbugs stopped this install/upgrade (exit $rc); pins changed: $changed; pinned now: ${pins:-none}"
  echo "$(date -Is) $msg" >> "$LOG"
  logger -t "$LOG_TAG" -p user.warning "$msg" 2>/dev/null || true
fi
exit $rc
