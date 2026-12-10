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
# unit-run-report.sh: mail a plain summary of every run of a systemd job,
# made for safe-weekly-update.sh.
#
# Purpose:      Hook it to the job as ExecStopPost= and you get one mail
#               after every run, success or failure: the result, the steps
#               that finished, the backups written, the composer and OS
#               packages that changed, the composer audit result, any
#               rollback in capitals, and on failure the last 40 lines of
#               the log. It reads the run's own output from the journal, so
#               the job needs no mail code of its own, and it never changes
#               the job's result.
# Requirements: bash, systemd (journalctl), sudo (to read the journal), and
#               a command that sends mail from stdin with the subject as
#               its first argument (MAIL_COMMAND, e.g. mail-with-fallback.sh).
# Tested on:    Debian 13.
# Set the values in the settings block, or in /etc/astrolabe/
# unit-run-report.conf (see "Config file" below), before use.
#
# Usage:        In the job's unit file:
#                   [Service]
#                   ExecStart=/usr/local/sbin/safe-weekly-update.sh
#                   ExecStopPost=/usr/local/sbin/unit-run-report.sh
#               systemd passes SERVICE_RESULT, EXIT_STATUS and INVOCATION_ID
#               to ExecStopPost=, which is how this finds the right run. By
#               hand (no INVOCATION_ID) it reports the last six hours of
#               UNIT's output.
#               NOTIFY_SUBJECT_PREFIX="[TEST] " lets a hand-run test mark its subject.
# Exit status:  the mail command's status; the job's own result stands.

set -uo pipefail

# ---- Settings -------------------------------------------------------------
UNIT=safe-weekly-update.service           # the job's unit
JOB_NAME="Site update"                    # how the job is named in the subject
MAIL_COMMAND=/usr/local/sbin/mail-with-fallback.sh
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
# Your values go in /etc/astrolabe/unit-run-report.conf (SCRIPTS_CONFIG_DIR changes
# the folder), in the same NAME=value form as the settings above, which
# it overrides. It is read as bash, so the script refuses it unless root
# owns it and nobody else can write it.
SCRIPTS_CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/unit-run-report.conf"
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

result=${SERVICE_RESULT:-unknown}
status=${EXIT_STATUS:-unknown}
inv=${INVOCATION_ID:-}

sudo journalctl --sync 2>/dev/null || true
if [ -n "$inv" ]; then
  log=$(sudo journalctl --no-pager -o cat _SYSTEMD_INVOCATION_ID="$inv" _TRANSPORT=stdout 2>/dev/null)
else
  log=$(sudo journalctl --no-pager -o cat -u "$UNIT" _TRANSPORT=stdout --since "-6h" 2>/dev/null)
fi
# Never mail the home directory path or an em-dash.
log=$(printf '%s\n' "$log" | sed -e "s#$HOME#~#g" -e 's/\xe2\x80\x94/-/g')

when=$(date '+%Y-%m-%d %H:%M %Z')

ok=0
if [ "$result" = "success" ] && [ "$status" = "0" ]; then
  ok=1
  outcome="Succeeded. All steps completed."
  subj="$JOB_NAME succeeded ($when)"
else
  failed=$(printf '%s\n' "$log" | sed -n 's/^ *\[FAILED\] //p' | tail -1)
  [ -n "$failed" ] || failed="none; the run stopped before the job started (see the log tail)"
  outcome="Stopped partway. Failed step: $failed (service result: $result, exit status: $status). Later steps did not run."
  subj="$JOB_NAME FAILED ($when)"
fi

steps=$(printf '%s\n' "$log" | sed -n 's/^ *\[ok\] *\(.*\)$/  done: \1/p')
[ -n "$steps" ] || steps="  (no step completed)"

# One labelled line per archive. safe-weekly-update.sh prints a
# "wrote <path> (<size>...)" line for each of its three backups; they are
# told apart by file name (db-update-*.sql.gz, files-update-*.tgz,
# code-update-*.tgz). The code line's list of included paths is dropped.
wrote=$(printf '%s\n' "$log" | sed -n 's/^wrote \(.*\)$/\1/p' | sed 's/): .*$/)/')
pick_backup() {
  printf '%s\n' "$wrote" | grep -E "/$1-update-[0-9-]+\\.$2 " | tail -1
}
nobackup="not written (the step did not finish)"
db_backup=$(pick_backup db 'sql\.gz'); files_backup=$(pick_backup files tgz); code_backup=$(pick_backup code tgz)
backups="  Database:       ${db_backup:-$nobackup}
  Uploaded files: ${files_backup:-$nobackup}
  Code:           ${code_backup:-$nobackup}"

composer_changes=$(printf '%s\n' "$log" \
  | sed -n 's/^ *- \(Upgrading\|Downgrading\|Installing\|Removing\) \([^ ]* ([^)]*)\).*$/  \1 \2/p' | sort -u)
[ -n "$composer_changes" ] || composer_changes="  none"

apt_changes=$(printf '%s\n' "$log" \
  | sed -n 's/^Unpacking \([^ ]*\) (\([^)]*\)) over (\([^)]*\)).*$/  \1 \3 => \2/p' | sort -u)
[ -n "$apt_changes" ] || apt_changes="  none"

if printf '%s\n' "$log" | grep -q '^ *\[ok\] *composer audit$'; then
  audit="Clean (no security advisories)."
elif printf '%s\n' "$log" | grep -q '^ *\[FAILED\] composer audit'; then
  audit="NOT clean. composer audit reported problems; see the log tail below."
else
  audit="Did not run (the update stopped before this step)."
fi

rollback=$(printf '%s\n' "$log" | sed -n 's/^ROLLBACK: /  /p')
if [ -n "$rollback" ]; then
  subj="$JOB_NAME FAILED and ROLLED BACK ($when)"
  outcome="$outcome

!!! THE UPDATE WAS ROLLED BACK !!!
$rollback"
fi

if printf '%s\n' "$log" | grep -q '^Mode: DRY RUN'; then
  subj="[DRY RUN, nothing changed] $subj"
  [ -n "$wrote" ] || backups="  none (dry runs take no backup)"
  outcome="$outcome (Dry run: nothing was changed; package lists below are empty by design.)"
fi

body="$JOB_NAME ($UNIT), $when.

Result: $outcome

Steps:
$steps

Backups:
$backups

Composer packages changed:
$composer_changes

OS packages changed:
$apt_changes

composer audit: $audit
"
if [ "$ok" -ne 1 ]; then
  body+="
Last 40 lines of the run log:
$(printf '%s\n' "$log" | tail -40)
"
fi
body+="
Full log: sudo journalctl -u $UNIT -n 500
"

# NOTIFY_SUBJECT_PREFIX: lets a hand-run test mark its subject.
subj="${NOTIFY_SUBJECT_PREFIX:-}$subj"

# MAIL_COMMAND reads the body on stdin, the subject in $1 (for example
# mail-with-fallback.sh: Drupal's SMTP setup, or msmtp when Drupal is down).
printf '%s' "$body" | "$MAIL_COMMAND" "$subj"
