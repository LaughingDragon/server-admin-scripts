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
# safe-weekly-update.sh: update a Drupal site and its server unattended,
# and roll the site back by itself if the update breaks it.
#
# Purpose:      One run does it all and stops at the first failing step,
#               printing a summary of what ran (easy to mail, see
#               unit-run-report.sh). If the update leaves the site broken,
#               it rolls the code back, then the OS packages, then the
#               database (see "Rollback" below).
# Requirements: bash, a composer-managed Drupal site with drush in
#               vendor/bin, composer, curl, gzip, tar, sudo rights for apt,
#               apache2ctl/systemctl and for running commands as the web
#               server user. Run it as the account that owns the code.
#               The companion scripts named in the settings:
#               offsite-backup.sh, drupal-files-backup.sh, geoip-refresh.sh,
#               scan-webroot-strays.sh, and an OS package rollback command.
# Tested on:    Debian 13.
# Set the values in the settings block, or in /etc/astrolabe/
# safe-weekly-update.conf (see "Config file" below), before use.
#
# Usage:        safe-weekly-update.sh            real update
#               safe-weekly-update.sh --dry-run  log each step, change nothing
#                                 (takes BACKUP_LOCK and runs the backup check
#                                 first, like the unit does; then no update
#                                 backups, no apt update, apt -s, no composer,
#                                 drush updatedb:status instead of updatedb,
#                                 no cache rebuild, permission check reports
#                                 but repairs nothing, smoke test runs, no
#                                 rollback). It mails nothing itself; only a
#                                 failed backup check mails its alert.
#               Suggested schedule: weekly, at a quiet hour, from a systemd
#               timer, with wait-for-apt-lock.sh as ExecStartPre= and
#               unit-run-report.sh as ExecStopPost=.
# Exit status:  0 all steps completed, 2 the directory check failed (nothing
#               changed), anything else: the failing step's status.
#
# Order: directory check -> DB backup (keep KEEP) -> files backup (keep
# FILES_KEEP) -> apt update/upgrade (+ Apache reload if PHP changed) ->
# code backup (keep CODE_KEEP) -> composer update drupal/* -W ->
# permission check -> drush updatedb + cr -> smoke test -> robots.txt and
# hardening guards -> DB-IP refresh (monthly, not fatal) -> composer audit
# -> code archive + bucket retention (not fatal) -> web root scan.
#
# Directory check: before anything changes, the project root, web root,
# config sync folder and backup folder must each be a real directory at
# the configured path (realpath, so no symlink points elsewhere), and the
# ones the run writes must be writable. Otherwise the run stops with exit
# 2, changes nothing, logs the reason and reports it like any failure.
#
# Offsite: the database dump, files backup and code backup each go to the
# bucket through offsite-backup.sh, are verified there (size and MD5), and
# then only the newest 2 of each kind stay local. An upload failure never
# stops the update: the step is marked "offsite upload FAILED" in the
# summary and nothing local is deleted.
#
# Permissions: only the DB dump and the code backup run under umask 077,
# each in its own subshell. Everything else, composer above all, runs
# under umask 022. A dump's umask 077 once leaked into composer, which
# wrote web/core and vendor as 700/600 and took the site down. The
# permission check after composer catches any repeat.
#
# Rollback: once composer has started, the site is never left on a failed
# update. The code is restored from this run's code backup when
#   - the smoke test fails, or
#   - composer itself fails, or
#   - a later step fails (before the smoke test) and composer changed
#     composer.lock.
# A failing step with no package change gets a smoke test only: the code
# is what ran before, so it is restored only if the smoke test fails.
# After the code restore: permission check, drush cr, smoke test again.
# If that still fails, the database is restored from this run's dump as
# well, then drush cr and a last smoke test. Every rollback line starts
# with "ROLLBACK:" and also goes to syslog (logger -t LOG_TAG).
#
# OS packages: when the smoke test still fails after the code restore and
# this run's apt step upgraded packages, APT_ROLLBACK reinstalls the
# previous .deb versions (it gets --since "<time before the upgrade>"),
# and the smoke test runs again before the database restore is tried. A
# failure in the apt step itself also gets a smoke test and, if that
# fails, this rollback. An apt-listbugs hold (a package with an open
# critical or grave bug) stops the first apt-get upgrade; it is run once
# more with the new pin in place.

set -Eeuo pipefail
umask 022

# ---- Settings -------------------------------------------------------------
SITE=/var/www/example                    # Drupal project root (composer.json, vendor/)
SYNC_DIR=config/sync                     # config sync folder, relative to SITE
BACKUPS=/var/backups/example             # this script's backups go here
KEEP=5                                   # newest database dumps kept
CODE_KEEP=2                              # newest code backups kept
FILES_KEEP=2                             # newest uploaded-files backups kept
WEB_USER=www-data                        # the web server account
WEB_GROUP=www-data
OFFSITE=/usr/local/sbin/offsite-backup.sh          # bucket upload + verify
BACKUP_LOCK=/run/lock/offsite-backup.lock          # shared with offsite-backup.sh;
                                                   # the unit holds it for a real run
BACKUP_MAX_AGE_H=24                                # back up first if none verified since
FILES_BACKUP=/usr/local/sbin/drupal-files-backup.sh
GEOIP_REFRESH=/usr/local/sbin/geoip-refresh.sh
STRAY_SCAN=/usr/local/sbin/scan-webroot-strays.sh
APT_ROLLBACK=/usr/local/sbin/apt-rollback          # reinstalls previous .debs: --since TIME
LISTBUGS_LOG=/var/log/apt-listbugs-hook.log        # named in the apt message only
SMOKE_HOST=example.com                   # must answer 200, checked on this server
SMOKE_LOCAL_IP=127.0.0.1
SMOKE_PATHS=(/ /user/login /robots.txt /core/misc/drupal.js)
ROBOTS_APPEND=assets/scaffold/robots-append.txt    # relative to SITE; its first
                                                   # line must be in web/robots.txt
HARDENING_CONF=/etc/apache2/conf-enabled/example-hardening.conf  # must exist
LOG_TAG=safe-weekly-update               # syslog tag and summary title
ALERT_MAIL=""                            # optional: also mail a failed directory
                                         # check (body on stdin, subject in $1);
                                         # the run's report mail reports it anyway
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
# Your values go in /etc/astrolabe/safe-weekly-update.conf (SCRIPTS_CONFIG_DIR changes
# the folder), in the same NAME=value form as the settings above, which
# it overrides. It is read as bash, so the script refuses it unless root
# owns it and nobody else can write it.
SCRIPTS_CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/safe-weekly-update.conf"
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

DRUSH=(sudo -u "$WEB_USER" "$SITE/vendor/bin/drush" --root="$SITE")
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

# What composer writes, as paths relative to $SITE. The code backup holds
# these; a rollback deletes the directories and unpacks the backup.
CODE_DIRS=(vendor web/core web/modules/contrib web/themes/contrib web/profiles/contrib web/libraries)
CODE_FILES=(composer.json composer.lock)
# Must be readable by the web server after every composer run.
PERM_DIRS=(web/core web/modules/contrib web/themes/contrib web/libraries vendor)

declare -a DONE=()
declare -a ROLLBACK_LOG=()
CURRENT=""
dump=""
code_backup=""
lock_before=""
CODE_TOUCHED=0   # composer has started: the code may differ from the backup
SITE_OK=0        # the post-update smoke test passed: no rollback after this
APT_TOUCHED=0    # the apt upgrade has started: OS packages may have changed
APT_SINCE=""     # dpkg.log time just before this run's apt upgrade (K2)

say_rollback() {
  ROLLBACK_LOG+=("$1")
  echo "ROLLBACK: $1"
  logger -t "$LOG_TAG" -p user.crit "ROLLBACK: $1" 2>/dev/null || true
}

summary() {
  local status=$1
  echo
  echo "================ $LOG_TAG summary ================"
  [ "$DRY" -eq 1 ] && echo "Mode: DRY RUN (nothing was changed)"
  for s in "${DONE[@]}"; do echo "  [ok]     $s"; done
  if [ "$status" -ne 0 ]; then
    echo "  [FAILED] $CURRENT (exit $status)"
    echo "Stopped at the first error. Later steps did not run."
  else
    echo "All steps completed."
  fi
  if [ "${#ROLLBACK_LOG[@]}" -gt 0 ]; then
    echo
    echo "!!!!!!!!!!!!!!!! UPDATE ROLLED BACK !!!!!!!!!!!!!!!!"
    for s in "${ROLLBACK_LOG[@]}"; do echo "  ROLLBACK: $s"; done
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
  fi
  echo "====================================================="
}

step() {
  CURRENT=$1
  echo
  echo "==> $1"
}
ok() { DONE+=("$CURRENT"); }

# Permission check: every file under PERM_DIRS readable by WEB_USER and
# every directory enterable and listable. With "repair", anything that
# fails gets chmod go=u-w (group and other get the owner's read and
# execute bits, never write; as in E1) and every repaired path is logged.
# Returns non-zero if anything is still unreadable afterwards.
www_blocked() {
  local d
  for d in "${PERM_DIRS[@]}"; do
    [ -e "$SITE/$d" ] || continue
    # The outer brackets matter: without them -print binds only to the
    # second test, and unreadable directories are never listed.
    sudo find "$SITE/$d" \( \
      \( -type d ! -perm -o=rx ! \( -group "$WEB_GROUP" -perm -g=rx \) ! \( -user "$WEB_USER" -perm -u=rx \) \) -o \
      \( ! -type d ! -perm -o=r ! \( -group "$WEB_GROUP" -perm -g=r \) ! \( -user "$WEB_USER" -perm -u=r \) \) \
      \) -print
  done
}
perm_check() {
  local mode=$1 list n
  list=$(mktemp)
  www_blocked > "$list"
  n=$(wc -l < "$list")
  if [ "$n" -eq 0 ]; then
    echo "permission check: every file and directory under ${PERM_DIRS[*]} is readable by $WEB_USER"
    rm -f "$list"
    return 0
  fi
  echo "permission check: $n path(s) NOT readable by $WEB_USER:"
  head -50 "$list" | sed 's/^/  /'
  if [ "$n" -gt 50 ]; then echo "  ... and $((n - 50)) more"; fi
  if [ "$mode" != "repair" ]; then
    rm -f "$list"
    return 1
  fi
  echo "repairing with chmod go=u-w (adds read/execute only, never write):"
  local replog p before
  replog=$(mktemp)
  while IFS= read -r p; do
    before=$(stat -c %a "$p")
    sudo chmod go=u-w "$p"
    printf '  repaired: %s (%s -> %s)\n' "$p" "$before" "$(stat -c %a "$p")" >> "$replog"
  done < "$list"
  head -50 "$replog"
  if [ "$n" -gt 50 ]; then echo "  ... and $((n - 50)) more repaired"; fi
  logger -t "$LOG_TAG" -p user.warning "permission check repaired $n path(s) under $SITE" 2>/dev/null || true
  rm -f "$list" "$replog"
  n=$(www_blocked | wc -l)
  if [ "$n" -ne 0 ]; then
    echo "permission check: $n path(s) still not readable by $WEB_USER after the repair"
    return 1
  fi
  echo "permission check: repaired; every path is readable by $WEB_USER now"
}

# Smoke test: each path must answer 200 from this server. One retry per
# path after 5 seconds, since the first hit after a cache rebuild is slow.
smoke_test() {
  local p code fails=0 try
  for p in "${SMOKE_PATHS[@]}"; do
    for try in 1 2; do
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 60 \
        --resolve "$SMOKE_HOST:443:$SMOKE_LOCAL_IP" "https://$SMOKE_HOST$p" || true)
      [ "$code" = "200" ] && break
      [ "$try" -eq 1 ] && sleep 5
    done
    echo "  $code $p"
    [ "$code" = "200" ] || fails=$((fails + 1))
  done
  if [ "$fails" -eq 0 ]; then
    echo "smoke test: all ${#SMOKE_PATHS[@]} pages returned 200"
    return 0
  fi
  echo "smoke test: $fails of ${#SMOKE_PATHS[@]} pages did NOT return 200"
  return 1
}

rollback() {
  local why=$1
  cd "$SITE"
  if [ "$CODE_TOUCHED" -eq 1 ] && [ -n "$code_backup" ]; then
    say_rollback "the update failed ($why); restoring the code from $code_backup"
    local d
    for d in "${CODE_DIRS[@]}"; do
      if [ -e "$d" ]; then rm -rf -- "${SITE:?}/$d"; fi
    done
    if tar -xzf "$code_backup" -C "$SITE"; then
      say_rollback "code and composer.lock restored"
    else
      say_rollback "UNPACKING THE CODE BACKUP FAILED; the site needs a manual restore from $code_backup"
      return 1
    fi
    perm_check repair || say_rollback "permission check still failing after the restore"
    "${DRUSH[@]}" cache:rebuild || say_rollback "drush cr failed after the code restore"
    if smoke_test; then
      say_rollback "smoke test passes on the restored code; the site is on the previous version"
      return 0
    fi
  else
    say_rollback "the update failed ($why) before composer ran; the code is unchanged"
  fi
  # OS packages upgraded by this run go back to their previous versions.
  if [ "$APT_TOUCHED" -eq 1 ] && [ -n "$APT_SINCE" ]; then
    say_rollback "smoke test failing; reinstalling the previous versions of OS packages upgraded since $APT_SINCE"
    local rb_out
    if rb_out=$(sudo "$APT_ROLLBACK" --since "$APT_SINCE" 2>&1); then
      say_rollback "OS packages rolled back: $(printf '%s' "$rb_out" | tail -n 2 | tr '\n' ' ')"
    else
      say_rollback "OS PACKAGE ROLLBACK INCOMPLETE: $(printf '%s' "$rb_out" | tail -n 3 | tr '\n' ' ')"
    fi
    { sudo apache2ctl configtest && sudo systemctl reload apache2; } || say_rollback "Apache reload after the package rollback failed"
    "${DRUSH[@]}" cache:rebuild || say_rollback "drush cr failed after the package rollback"
    if smoke_test; then
      say_rollback "smoke test passes after the OS package rollback"
      return 0
    fi
  fi
  if [ -z "$dump" ]; then
    say_rollback "SMOKE TEST STILL FAILING; no database dump from this run to restore; THE SITE NEEDS MANUAL WORK"
    return 1
  fi
  say_rollback "smoke test still failing; restoring the database from $dump as well"
  if zcat "$dump" | "${DRUSH[@]}" sql:cli; then
    say_rollback "database restored"
  else
    say_rollback "DATABASE RESTORE FAILED"
  fi
  "${DRUSH[@]}" cache:rebuild || say_rollback "drush cr failed after the database restore"
  if smoke_test; then
    say_rollback "smoke test passes on the restored code and database"
    return 0
  fi
  say_rollback "SMOKE TEST STILL FAILING AFTER THE FULL RESTORE; THE SITE IS DOWN AND NEEDS MANUAL WORK"
  return 1
}

# On every exit after composer has started and before the smoke test has
# passed: decide whether to roll back (rules at the top of this file).
on_exit() {
  local rc=$?
  set +e
  if [ "$DRY" -eq 0 ] && { [ "$CODE_TOUCHED" -eq 1 ] || [ "$APT_TOUCHED" -eq 1 ]; } && [ "$SITE_OK" -eq 0 ]; then
    local failed_step=$CURRENT why=""
    echo
    echo "==> after the failure in \"$failed_step\": check that the site still works"
    if [ "$CODE_TOUCHED" -eq 0 ]; then
      echo "composer has not run, so the code is what ran before; smoke test only"
      smoke_test || why="smoke test failed after \"$failed_step\" failed"
    elif [[ "$failed_step" == composer\ update* ]]; then
      why="composer update failed partway"
    elif [ "$failed_step" = "smoke test" ]; then
      why="smoke test failed"
    elif [ "$(sha256sum < "$SITE/composer.lock")" != "$lock_before" ]; then
      why="\"$failed_step\" failed after composer changed packages"
    else
      echo "composer changed no package, so the code is what ran before; smoke test only"
      "${DRUSH[@]}" cache:rebuild
      perm_check repair
      smoke_test || why="smoke test failed after \"$failed_step\" failed"
    fi
    if [ -n "$why" ]; then
      rollback "$why"
    fi
  fi
  summary "$rc"
  exit "$rc"
}
trap on_exit EXIT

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

# 0. Nothing has changed yet. Every directory the run uses must be the
#    real directory the settings name (no symlink pointing elsewhere), and
#    writable where the run writes. If one is not, stop here: the summary
#    shows the failed step and the reason, and the run's own report mail
#    (unit-run-report.sh as ExecStopPost=) sends it.
# Dry run: the same backup check and lock as the unit (ExecStartPre=
# offsite-backup.sh ensure-recent, ExecStart= under flock on BACKUP_LOCK).
# The check takes and releases the lock itself, so it runs first.
if [ "$DRY" -eq 1 ]; then
  step "backup check (verified full backup in the last $BACKUP_MAX_AGE_H h, else back up now)"
  if ! "$OFFSITE" ensure-recent "$BACKUP_MAX_AGE_H"; then
    echo "(dry run) the backup failed: a real update would be HELD here (alert mailed)"
    exit 1
  fi
  ok
  step "shared lock $BACKUP_LOCK"
  exec 8>"$BACKUP_LOCK"
  flock -w 7200 8 || { echo "the lock is still held after 2 hours"; exit 1; }
  echo "(dry run) holding $BACKUP_LOCK until the end of the run"
  ok
fi

step "directory check"
if ! check_dirs "$SITE:w" "$SITE/web:w" "$SITE/$SYNC_DIR" "$BACKUPS:w"; then
  echo "Nothing was changed."
  dir_check_failed "$LOG_TAG"
fi
echo "ok: $SITE, $SITE/web, $SITE/$SYNC_DIR, $BACKUPS"
ok

cd "$SITE"

# 1. Database backup, keeping the newest $KEEP of this script's dumps.
#    Only db-update-*.sql.gz is rotated; hand-made dumps are left alone.
#    umask 077 applies inside this subshell only.
step "Database backup to $BACKUPS"
if [ "$DRY" -eq 1 ]; then
  echo "(dry run) would write $BACKUPS/db-update-$(date +%Y%m%d-%H%M%S).sql.gz and keep the newest $KEEP"
  "${DRUSH[@]}" sql:query "SELECT 1" >/dev/null
else
  dump="$BACKUPS/db-update-$(date +%Y%m%d-%H%M%S).sql.gz"
  (
    umask 077
    "${DRUSH[@]}" sql:dump --gzip > "$dump"
  )
  gzip -t "$dump"
  echo "wrote $dump ($(du -h "$dump" | cut -f1))"
  # shellcheck disable=SC2012  # our own fixed file names, newest first
  ls -1t "$BACKUPS"/db-update-*.sql.gz | tail -n +$((KEEP + 1)) | xargs -r rm -v
  if "$OFFSITE" put db-update "$dump"; then
    CURRENT="$CURRENT (offsite: uploaded + verified)"
  else
    CURRENT="$CURRENT (offsite upload FAILED, kept locally)"
  fi
fi
ok

# 1b. Uploaded files backup: the public and private files folders,
#     without the Twig cache, image-style derivatives and CSS/JS aggregates
#     (see drupal-files-backup.sh). Keeps the newest $FILES_KEEP.
step "Uploaded files backup to $BACKUPS"
if [ "$DRY" -eq 1 ]; then
  echo "(dry run) would write $BACKUPS/files-update-$(date +%Y%m%d-%H%M%S).tgz and keep the newest $FILES_KEEP"
else
  # The files backup uploads it too (exit 3: written, upload failed).
  frc=0
  "$FILES_BACKUP" "$BACKUPS/files-update-$(date +%Y%m%d-%H%M%S).tgz" || frc=$?
  [ "$frc" -eq 0 ] || [ "$frc" -eq 3 ] || false
  # shellcheck disable=SC2012  # our own fixed file names, newest first
  ls -1t "$BACKUPS"/files-update-*.tgz | tail -n +$((FILES_KEEP + 1)) | xargs -r rm -v
  if [ "$frc" -eq 0 ]; then
    CURRENT="$CURRENT (offsite: uploaded + verified)"
  else
    CURRENT="$CURRENT (offsite upload FAILED, kept locally)"
  fi
fi
ok

# 2. OS packages.
step "apt update and upgrade"
if [ "$DRY" -eq 1 ]; then
  echo "(dry run) would run: apt-get update; apt-get -y upgrade (simulated below on the current lists)"
else
  sudo apt-get update
fi
php_pkgs() { { dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' 'php*' 'libapache2-mod-php*' 2>/dev/null || true; } | awk '$1 == "ii" {print $2, $3}' | sort; }
php_before=$(php_pkgs)
if [ "$DRY" -eq 1 ]; then
  sudo apt-get -s upgrade | grep -E '^(Inst|[0-9]+ upgraded)' || true
else
  APT_SINCE=$(date '+%Y-%m-%d %H:%M:%S')
  APT_TOUCHED=1
  if ! sudo DEBIAN_FRONTEND=noninteractive apt-get -y upgrade; then
    # apt-listbugs stops the run when a package has an open critical or
    # grave bug, after pinning it (logged in $LISTBUGS_LOG).
    # The second run skips the pinned version.
    echo "apt-get upgrade stopped (see $LISTBUGS_LOG for an apt-listbugs hold); running it once more"
    sudo DEBIAN_FRONTEND=noninteractive apt-get -y upgrade
  fi
fi
ok

# 2a. A PHP upgrade only takes effect in mod_php after Apache reloads.
#     needrestart usually does this during the upgrade already; this makes
#     sure of it. Graceful: no request is dropped.
step "Apache graceful reload after a PHP package change"
if [ "$DRY" -eq 1 ]; then
  echo "(dry run) would reload Apache if any php package changed"
elif [ "$(php_pkgs)" != "$php_before" ]; then
  diff <(echo "$php_before") <(php_pkgs) | grep '^[<>]' || true
  sudo apache2ctl configtest
  sudo systemctl reload apache2
  echo "Apache reloaded"
else
  echo "no php package changed, no reload needed"
fi
ok

# 2b. Code backup for the rollback: everything composer writes. Keeps the
#     newest $CODE_KEEP (a small disk may not hold one more).
#     umask 077 applies inside this subshell only.
step "Code backup to $BACKUPS"
if [ "$DRY" -eq 1 ]; then
  echo "(dry run) would write $BACKUPS/code-update-$(date +%Y%m%d-%H%M%S).tgz and keep the newest $CODE_KEEP"
else
  # Delete the older ones first: there is room for two, not three.
  { ls -1t "$BACKUPS"/code-update-*.tgz 2>/dev/null || true; } | tail -n +"$CODE_KEEP" | xargs -r rm -v
  code_backup="$BACKUPS/code-update-$(date +%Y%m%d-%H%M%S).tgz"
  parts=()
  # Scaffold files composer rewrites in the web root and project root
  # come after the packages.
  for p in "${CODE_FILES[@]}" "${CODE_DIRS[@]}" \
           web/*.php web/*.txt web/.htaccess web/.ht.router.php web/example.gitignore \
           autoload_runtime.php .editorconfig .gitattributes; do
    if [ -e "$p" ]; then parts+=("$p"); fi
  done
  (
    umask 077
    tar -czf "$code_backup" "${parts[@]}"
  )
  gzip -t "$code_backup"
  echo "wrote $code_backup ($(du -h "$code_backup" | cut -f1)): ${parts[*]}"
  if "$OFFSITE" put code-update "$code_backup"; then
    CURRENT="$CURRENT (offsite: uploaded + verified)"
  else
    CURRENT="$CURRENT (offsite upload FAILED, kept locally)"
  fi
fi
ok

# 3. Drupal packages with their dependencies.
step "composer update drupal/* --with-all-dependencies"
if [ "$DRY" -eq 1 ]; then
  echo "(dry run) would run: composer update 'drupal/*' --with-all-dependencies --no-interaction"
else
  lock_before=$(sha256sum < composer.lock)
  CODE_TOUCHED=1
  echo "umask for composer: $(umask)"
  composer update 'drupal/*' --with-all-dependencies --no-interaction
fi
ok

# 3a. Everything composer wrote must be readable by the web server.
step "permission check ($WEB_USER can read the code)"
if [ "$DRY" -eq 1 ]; then
  perm_check report || echo "(dry run) a real run would repair these"
else
  perm_check repair
fi
ok

# 4. Database updates and cache rebuild.
step "drush updatedb and cache rebuild"
if [ "$DRY" -eq 1 ]; then
  echo "(dry run) would run: drush updatedb -y; drush cache:rebuild. Pending now:"
  "${DRUSH[@]}" updatedb:status
else
  "${DRUSH[@]}" updatedb -y
  "${DRUSH[@]}" cache:rebuild
fi
ok

# 4a. The pages that must work. A failure here triggers the rollback.
step "smoke test"
smoke_test
SITE_OK=1
ok

# Post-update guards: the robots.txt append and the Apache hardening,
# which a core scaffold update could drop.
step "robots.txt append and Apache hardening present"
grep -qF -f <(grep -v '^\s*$' "$ROBOTS_APPEND" | head -1) web/robots.txt \
  || { echo "robots.txt is missing the lines from $ROBOTS_APPEND"; false; }
[ -e "$HARDENING_CONF" ] \
  || { echo "$(basename "$HARDENING_CONF") is not enabled"; false; }
ok

# 5. DB-IP region database (monthly release, picked up on the first run
#    after it appears). Not fatal: on a failed download or parse the old
#    file stays in place, and the summary says so.
step "DB-IP region database refresh"
geoip_args=()
[ "$DRY" -eq 1 ] && geoip_args=(--dry-run)
if "$GEOIP_REFRESH" "${geoip_args[@]}"; then
  ok
else
  DONE+=("$CURRENT: FAILED, kept the previous file (see above)")
fi

# 6. Security advisories.
step "composer audit"
if [ "$DRY" -eq 1 ]; then
  echo "(dry run) would run: composer audit --no-interaction"
else
  composer audit --no-interaction
fi
ok

# 6a. Code archive (see offsite-backup.sh code-archive): custom code,
#     scripts, units, config sync, composer.json + lock; the newest few
#     stay in the bucket. Then the bucket retention (90 days, one
#     database dump per month for 366 days). Not fatal.
step "code archive and bucket retention"
if [ "$DRY" -eq 1 ]; then
  echo "(dry run) would upload a code archive and apply the bucket retention"
  "$OFFSITE" retention --dry-run || true
  ok
elif "$OFFSITE" code-archive && "$OFFSITE" retention; then
  ok
else
  DONE+=("$CURRENT: FAILED (see above); the update itself is unaffected")
fi

# 7. Stray files in the web root (always last).
step "web root stray-file scan"
"$STRAY_SCAN"
ok
