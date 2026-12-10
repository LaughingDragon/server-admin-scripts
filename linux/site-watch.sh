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
# site-watch.sh: outage alerts for a website, with one "recovered" mail.
#
# Purpose:      Run every few minutes from a systemd timer (as the web
#               server user is fine). It fetches a few pages through the
#               public address; each must answer 200.
#                 - 2 failed checks in a row: an ALERT mail, then at most
#                   one more per hour while the site stays down.
#                 - First good check after an alert: one RECOVERED mail.
#               A single blip never wakes anyone.
# Requirements: bash, curl, and a command that sends mail from stdin with
#               the subject as its first argument (MAIL, for example
#               mail-with-fallback.sh: Drupal's SMTP setup, or msmtp when
#               Drupal itself is down).
# Tested on:    Debian 13.
# Set the values in the settings block, or in /etc/astrolabe/
# site-watch.conf (see "Config file" below), before use.
#
# Usage:        site-watch.sh
# State:        failure count, down since, last alert: kept in STATE
#               ($STATE_DIRECTORY from the unit's StateDirectory=), as
#               shell assignments this script writes and reads back.
# Overrides, for testing only:
#   SITE_WATCH_BASE   base URL instead of BASE
#   SITE_WATCH_STATE  state directory instead of STATE
#   SITE_WATCH_TAG    prefix for the mail subjects, e.g. "[TEST] "
# Exit status:  0 (the result is in the mail and the journal), 2 when the
#               state folder fails its directory check.

set -uo pipefail

# ---- Settings -------------------------------------------------------------
BASE=https://example.com
PATHS=(/ /about /robots.txt /core/misc/drupal.js)
FAILS_TO_ALERT=2
REALERT_SECONDS=3600
INTERVAL_WORDS="5 minutes"              # how often the timer runs, for the mail
MAIL=/usr/local/sbin/mail-with-fallback.sh
ERROR_LOG=/var/log/apache2/error.log    # named in the alert, "look first"
WATCH_UNIT=site-watch.service
STATE_DEFAULT=/var/lib/site-watch
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
# Your values go in /etc/astrolabe/site-watch.conf (SCRIPTS_CONFIG_DIR changes
# the folder), in the same NAME=value form as the settings above, which
# it overrides. It is read as bash, so the script refuses it unless root
# owns it and nobody else can write it.
SCRIPTS_CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/site-watch.conf"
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

BASE=${SITE_WATCH_BASE:-$BASE}
STATE=${SITE_WATCH_STATE:-${STATE_DIRECTORY:-$STATE_DEFAULT}}
TAG=${SITE_WATCH_TAG:-}
HOST=${BASE#*://}; HOST=${HOST%%/*}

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

# The state folder must be the real, writable directory the settings
# name (systemd's StateDirectory= creates it; this no longer does). If not, say so through MAIL at most once an hour (this runs every
# few minutes) and stop.
if ! check_dirs "$STATE:w"; then
  stamp="${TMPDIR:-/var/tmp}/site-watch-dircheck.$(id -u)"
  if [ ! -e "$stamp" ] || [ $(( $(date +%s) - $(stat -c %Y "$stamp") )) -ge 3600 ]; then
    touch "$stamp" 2>/dev/null || true
    ALERT_MAIL=$MAIL
  fi
  dir_check_failed site-watch
fi
f="$STATE/state"
fails=0 down_since=0 last_alert=0 alerted=0
# shellcheck disable=SC1090
[ -r "$f" ] && . "$f"

save() {
  printf 'fails=%d\ndown_since=%d\nlast_alert=%d\nalerted=%d\n' \
    "$fails" "$down_since" "$last_alert" "$alerted" > "$f.new" && mv -f "$f.new" "$f"
}

now=$(date +%s)
report=""
bad=0
for p in "${PATHS[@]}"; do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 "$BASE$p" || true)
  report+="  $code $BASE$p"$'\n'
  [ "$code" = "200" ] || bad=$((bad + 1))
done
when() { date -d "@$1" '+%Y-%m-%d %H:%M:%S %Z'; }

if [ "$bad" -eq 0 ]; then
  if [ "$alerted" -eq 1 ]; then
    mins=$(( (now - down_since) / 60 ))
    body="The site is answering again.

Down since: $(when "$down_since") (first failed check)
Recovered: $(when "$now")
Down for about $mins minutes.

Checks now:
$report"
    if printf '%s' "$body" | "$MAIL" "${TAG}RECOVERED: $HOST is back up"; then
      echo "recovered; mail sent"
    else
      echo "recovered; the recovered mail could not be sent"
    fi
  else
    echo "ok: all ${#PATHS[@]} pages 200"
  fi
  fails=0 down_since=0 last_alert=0 alerted=0
  save
  exit 0
fi

fails=$((fails + 1))
[ "$down_since" -eq 0 ] && down_since=$now
echo "check failed ($bad of ${#PATHS[@]} pages), $fails in a row:"
printf '%s' "$report"

if [ "$fails" -ge "$FAILS_TO_ALERT" ] && [ $((now - last_alert)) -ge "$REALERT_SECONDS" ]; then
  if [ "$alerted" -eq 1 ]; then again=" (still down)"; else again=""; fi
  body="The site failed $fails checks in a row (one every $INTERVAL_WORDS)$again.

Down since: $(when "$down_since") (first failed check)
Checked: $(when "$now")

Checks:
$report
Next alert at most one hour from now while it stays down; one
RECOVERED mail when it answers again.

Look first: sudo tail -n 30 $ERROR_LOG
Watcher log: journalctl -u $WATCH_UNIT -n 50"
  if printf '%s' "$body" | "$MAIL" "${TAG}ALERT: $HOST is DOWN$again"; then
    last_alert=$now
    alerted=1
    echo "alert mail sent"
  else
    echo "alert mail could not be sent; will try again on the next check"
  fi
fi
save
exit 0
