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
# offsite-backup.sh: copy backups to a Cloud Storage bucket, prove they
# arrived intact, then keep only the newest few on local disk.
#
# Purpose:      A backup on the same disk as the thing it backs up is a
#               hope, not a backup. Every file is uploaded, then its size
#               and MD5 in the bucket are compared with the local file;
#               only then are old local copies of the same kind deleted.
#               It also keeps one database dump per month for a year,
#               applies the bucket retention, uploads a code archive and
#               makes the pre-change backups taken before any big change.
# Requirements: bash, gcloud (Google Cloud CLI) signed in with an account
#               that can write to the bucket, python3 (for the MD5), tar,
#               sudo (code archive), and for "directive": drush in the
#               site's vendor/bin and drupal-files-backup.sh.
# Tested on:    Debian 13.
# Set the values in the settings block, or in /etc/astrolabe/
# offsite-backup.conf (see "Config file" below), before use.
#
# Usage:        offsite-backup.sh put KIND PATH...   upload, verify size + MD5 against
#                                                    the bucket, then keep only the
#                                                    newest LOCAL_KEEP of KIND locally
#               offsite-backup.sh code-archive       build + upload the code archive,
#                                                    keep the newest ARCHIVE_KEEP in the bucket
#               offsite-backup.sh directive ID       pre-change backup: db, custom
#                                                    code, config sync, files; upload and
#                                                    verify, then delete every OTHER local
#                                                    pre-* or weekly-* backup (one stays local)
#               offsite-backup.sh weekly             scheduled backup, same contents, to
#                                                    weekly/<date>/; mails ALERT_SUBJECT if it
#                                                    fails, or if too little disk is left
#                                                    for a local copy (then each part is
#                                                    streamed to the bucket, nothing on disk)
#               offsite-backup.sh weekly --test-stream  force the streamed path into test/
#               offsite-backup.sh ensure-recent [H]  before a site update: back up first unless a
#                                                    full backup verified in the last H hours (24);
#                                                    exit 1 (update held, alert mailed) if it fails
#               offsite-backup.sh weekly --test-alert  make nothing; send the alert mail
#                                                    once, marked as a test
#               offsite-backup.sh freshness          mail ALERT_SUBJECT if the newest object
#                                                    in the bucket is older than STALE_DAYS
#               offsite-backup.sh verify OBJECT PATH compare one object with a file
#               offsite-backup.sh retention [--dry-run]  apply the retention below
#               OFFSITE_NO_PRUNE=1 offsite-backup.sh put ...   upload, delete nothing
# Exit status:  0 done and verified, 1 an upload did not verify (nothing local
#               was deleted), 2 usage, or a failed directory check (nothing changed).
#
# KIND (bucket prefix / local pattern in BACKUPS):
#   db-update   db/          db-update-*.sql.gz        (safe-weekly-update.sh)
#   db-manual   db/          db-*.sql.gz, not db-update (hand-made dumps)
#   files       files/       files-update-*.tgz        (safe-weekly-update.sh)
#   code-update code-update/ code-update-*.tgz         (safe-weekly-update.sh rollback)
#   directive   directive/   pre-*/ directories        (one per change)
#   weekly      weekly/      weekly-*/ directories     (the weekly timer; the
#                                                       bucket folder is the date)
#   misc        misc/       anything else; never pruned locally
#
# Every object gets custom-time = the file's mtime, so retention counts
# from when the backup was made, not when it was uploaded: delete after
# RETENTION_DAYS, except monthly-db/ (one database dump per calendar
# month: the first one uploaded for that month) after LONG_DAYS. An
# account that may not set a bucket lifecycle rule can run "retention"
# weekly instead (safe-weekly-update.sh does); a native lifecycle rule
# set in the console would do the same.
# Local copies are deleted only after their own upload verified, and only
# beyond the newest LOCAL_KEEP of their kind. Exit status is non-zero if
# any upload failed to verify; nothing local is deleted in that case.
set -Eeuo pipefail
umask 077

# ---- Settings -------------------------------------------------------------
BUCKET=gs://example-backups              # no trailing slash
BACKUPS=/var/backups/example             # where the local backups live
LOCAL_KEEP=2                             # newest N of each kind kept locally
ARCHIVE_KEEP=4                           # newest code archives kept in the bucket
RETENTION_DAYS=90
LONG_DAYS=366                            # for monthly-db/
SITE=/var/www/example                    # Drupal project root, for "directive"
CUSTOM_CODE=(web/modules/custom web/themes/custom)   # relative to SITE
FILES_BACKUP=/usr/local/sbin/drupal-files-backup.sh
STATUS_FILE=/var/backups/example/.offsite-last       # "epoch object" of the last
                                                     # verified upload
LOCK_FILE=/run/lock/offsite-backup.lock  # directive and weekly backups take it, so
LOCK_WAIT=7200                           # they never overlap (seconds to wait)
MIN_FREE_MB=1536                         # weekly: if less would be left on / after
                                         # the backup, no local copy (offsite only)
STREAM_CHUNK=8Mi                         # low-disk path: gcloud upload chunk (memory)
STALE_DAYS=8                             # freshness: alert past this age
ALERT_SUBJECT="Backup missing or failed"
ARCHIVE_PATHS=(/var/www/example/web/modules/custom /var/www/example/web/themes/custom
               /var/www/example/config/sync /var/www/example/composer.json
               /var/www/example/composer.lock /usr/local/sbin/offsite-backup.sh)
ARCHIVE_GLOBS=('/usr/local/sbin/*.sh' '/etc/systemd/system/site-*')   # added if they exist
ALERT_MAIL=""                            # optional: mail a failed directory check
                                         # (body on stdin, subject in $1)
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
# Your values go in /etc/astrolabe/offsite-backup.conf (SCRIPTS_CONFIG_DIR changes
# the folder), in the same NAME=value form as the settings above, which
# it overrides. It is read as bash, so the script refuses it unless root
# owns it and nobody else can write it.
SCRIPTS_CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/offsite-backup.conf"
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

export CLOUDSDK_CORE_DISABLE_PROMPTS=1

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

log() { echo "offsite: $*"; }

md5b64() { python3 -I -c 'import base64,hashlib,sys
h=hashlib.md5()
with open(sys.argv[1],"rb") as f:
    for b in iter(lambda: f.read(1<<20), b""): h.update(b)
print(base64.b64encode(h.digest()).decode())' "$1"; }

# verify OBJECT PATH: size and MD5 of the object equal the local file's.
verify() {
  local obj=$1 path=$2 remote lsize lmd5
  remote=$(gcloud storage objects describe "$obj" --format='value(size,md5_hash)' 2>/dev/null) || {
    log "VERIFY FAILED: $obj not found"; return 1; }
  lsize=$(stat -c %s "$path"); lmd5=$(md5b64 "$path")
  if [ "$remote" = "$lsize	$lmd5" ]; then
    return 0
  fi
  log "VERIFY FAILED: $obj is '$remote', local $path is '$lsize $lmd5'"
  return 1
}

# upload_one PATH OBJECT: upload with custom-time, then verify.
upload_one() {
  local path=$1 obj=$2 ct
  ct=$(date -u -d "@$(stat -c %Y "$path")" +%Y-%m-%dT%H:%M:%SZ)
  if verify "$obj" "$path" >/dev/null 2>&1; then
    log "already in bucket, verified: $obj"
    return 0
  fi
  gcloud storage cp --no-user-output-enabled --custom-time="$ct" "$path" "$obj" || {
    log "UPLOAD FAILED: $path"; return 1; }
  verify "$obj" "$path" || return 1
  log "uploaded + verified: $obj ($(du -h "$path" | cut -f1))"
  # A status page or dashboard can read the last verified upload from here.
  echo "$(date +%s) $obj" > "$STATUS_FILE"
}

# monthly_copy OBJECT PATH: first database dump of its month also goes to
# monthly-db/YYYY-MM/ (kept LONG_DAYS).
monthly_copy() {
  local obj=$1 path=$2 month dest
  month=$(date -d "@$(stat -c %Y "$path")" +%Y-%m)
  if gcloud storage ls "$BUCKET/monthly-db/$month/" >/dev/null 2>&1; then
    return 0
  fi
  dest="$BUCKET/monthly-db/$month/$(echo "${obj#"$BUCKET"/}" | tr '/' '_')"
  upload_one "$path" "$dest" && log "monthly database copy for $month: $dest"
}

prefix_for() {
  case $1 in
    db-update|db-manual) echo db ;;
    files) echo files ;;
    code-update) echo code-update ;;
    directive) echo directive ;;
    weekly) echo weekly ;;
    misc) echo misc ;;
    *) log "unknown kind $1"; return 1 ;;
  esac
}

# Our own fixed file names, so ls -t is safe here.
# shellcheck disable=SC2010,SC2012
local_list() {   # newest first
  case $1 in
    db-update) ls -1dt "$BACKUPS"/db-update-*.sql.gz 2>/dev/null ;;
    db-manual) ls -1dt "$BACKUPS"/db-*.sql.gz 2>/dev/null | grep -v '/db-update-' ;;
    files) ls -1dt "$BACKUPS"/files-update-*.tgz 2>/dev/null ;;
    code-update) ls -1dt "$BACKUPS"/code-update-*.tgz 2>/dev/null ;;
    directive) ls -1dt "$BACKUPS"/pre-*/ 2>/dev/null | sed 's:/$::' ;;
    weekly) ls -1dt "$BACKUPS"/weekly-*/ 2>/dev/null | sed 's:/$::' ;;
    full) ls -1dt "$BACKUPS"/pre-*/ "$BACKUPS"/weekly-*/ 2>/dev/null | sed 's:/$::' ;;
    misc) : ;;
  esac
}

# bucket_name KIND PATH: the folder or file name used in the bucket. A
# weekly backup's folder is its date (weekly-2026-12-20-031700 -> 2026-12-20).
bucket_name() {
  local b
  b=$(basename "$2")
  if [ "$1" = weekly ]; then
    b=${b#weekly-}; b=${b:0:10}
  fi
  echo "$b"
}

# put_path KIND PATH: upload a file, or every file of a directory.
put_path() {
  local kind=$1 path=$2 prefix f obj rc=0
  prefix=$(prefix_for "$kind")
  if [ -d "$path" ]; then
    while IFS= read -r f; do
      obj="$BUCKET/$prefix/$(bucket_name "$kind" "$path")/${f#"$path"/}"
      if upload_one "$f" "$obj"; then
        case $f in *.sql.gz) monthly_copy "$obj" "$f" || rc=1 ;; esac
      else
        rc=1
      fi
    done < <(find "$path" -type f | sort)
  else
    obj="$BUCKET/$prefix/$(basename "$path")"
    if upload_one "$path" "$obj"; then
      case $path in *.sql.gz) monthly_copy "$obj" "$path" || rc=1 ;; esac
    else
      rc=1
    fi
  fi
  return $rc
}

# prune_local KIND: delete local copies beyond the newest LOCAL_KEEP, each only if
# every one of its files matches the bucket (size + MD5, from one listing
# of the prefix rather than one request per file).
prune_local() {
  local kind=$1 prefix p f ok listing want
  [ "$kind" = misc ] && return 0
  [ "${OFFSITE_NO_PRUNE:-0}" = 1 ] && return 0
  prefix=$(prefix_for "$kind")
  listing=$(mktemp)
  gcloud storage objects list "$BUCKET/$prefix/**" \
    --format='value[separator="\t"](name,size,md5_hash)' > "$listing" 2>/dev/null || true
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    ok=1
    while IFS= read -r f; do
      if [ -d "$p" ]; then want="$prefix/$(basename "$p")/${f#"$p"/}"; else want="$prefix/$(basename "$p")"; fi
      grep -qxF "$want	$(stat -c %s "$f")	$(md5b64 "$f")" "$listing" || { ok=0; break; }
    done < <(if [ -d "$p" ]; then find "$p" -type f; else echo "$p"; fi)
    if [ $ok -eq 1 ]; then
      rm -rf -- "$p"; log "local copy removed (offsite, verified): $p"
    else
      log "kept local $p: not (yet) verified in the bucket"
    fi
  done < <(local_list "$kind" | tail -n +$((LOCAL_KEEP + 1)))
  rm -f "$listing"
}

cmd_put() {
  local kind=$1; shift
  local p rc=0
  for p in "$@"; do put_path "$kind" "$p" || rc=1; done
  if [ $rc -eq 0 ]; then prune_local "$kind"; else log "upload problems: nothing local deleted"; fi
  return $rc
}

# Code archive: everything in ARCHIVE_PATHS (custom code, config sync,
# composer files, scripts) plus whatever ARCHIVE_GLOBS match (timer scripts
# and units), packed as root so root-only files come along, and uploaded.
cmd_code_archive() {
  local ts out tmp
  ts=$(date +%Y%m%d-%H%M%S)
  tmp=$(mktemp -d); out="$tmp/code-archive-$ts.tgz"
  local parts=("${ARCHIVE_PATHS[@]#/}")
  local f g
  for g in "${ARCHIVE_GLOBS[@]}"; do
    for f in $g; do   # unquoted on purpose: expands the pattern
      [ -e "$f" ] && parts+=("${f#/}")
    done
  done
  local have=()
  for f in "${parts[@]}"; do sudo test -e "/$f" && have+=("$f"); done
  # The archive belongs to this account on purpose; sudo only reads.
  # shellcheck disable=SC2024
  sudo tar -C / -czf - --exclude='*/node_modules' --exclude='*/.git' "${have[@]}" > "$out"
  gzip -t "$out"
  log "code archive $(du -h "$out" | cut -f1), $(tar -tzf "$out" | grep -vc '/$') files"
  local obj="$BUCKET/code-archive/code-archive-$ts.tgz" rc=0
  upload_one "$out" "$obj" || rc=1
  rm -rf -- "$tmp"
  [ $rc -eq 0 ] || return 1
  # Newest $ARCHIVE_KEEP stay in the bucket.
  gcloud storage ls "$BUCKET/code-archive/" | sort -r | tail -n +$((ARCHIVE_KEEP + 1)) | while IFS= read -r o; do
    gcloud storage rm --no-user-output-enabled "$o" && log "bucket: removed old code archive $o"
  done
}

# alert BODY...: mail ALERT_SUBJECT through ALERT_MAIL (body as given),
# and log it. Without ALERT_MAIL the text only goes to stderr and syslog.
alert() {
  local body
  body="$(printf '%s\n' "$@")"
  logger -t offsite-backup -p user.err "$ALERT_SUBJECT: $(printf '%s' "$body" | head -1)" 2>/dev/null || true
  if [ -n "${ALERT_MAIL:-}" ]; then
    printf '%s\n' "$body" | "$ALERT_MAIL" "$ALERT_SUBJECT" >/dev/null 2>&1 \
      && log "alert mailed: $ALERT_SUBJECT" \
      || { log "the alert mail could not be sent"; return 1; }
  else
    printf '%s\n%s\n' "$ALERT_SUBJECT" "$body" >&2
  fi
}

# take_lock: directive and weekly backups, and the weekly site update,
# share LOCK_FILE, so each waits for the others (up to LOCK_WAIT seconds)
# and they never overlap. Taking it again in the same run is a no-op.
take_lock() {
  [ -n "${LOCK_HELD:-}" ] && return 0
  exec 9>"$LOCK_FILE"
  flock -w "$LOCK_WAIT" 9 || { log "another backup or update still holds $LOCK_FILE after ${LOCK_WAIT}s"; return 1; }
  LOCK_HELD=1
}

# mark_full WHERE: record a full backup that is verified offsite. The
# site update reads this (ensure-recent) to decide whether to back up first.
mark_full() {
  echo "$(date +%s) $1" > "$BACKUPS/.full-last"
}

# make_backup DIR: db.sql.gz, custom-code.tgz, config-sync.tgz, files.tgz.
make_backup() {
  local b=$1
  mkdir -m 700 "$b"
  (cd "$SITE" && vendor/bin/drush sql:dump --gzip --result-file="$b/db.sql" >/dev/null)
  gzip -t "$b/db.sql.gz"
  tar -C "$SITE" -czf "$b/custom-code.tgz" "${CUSTOM_CODE[@]}"
  tar -C "$SITE" -czf "$b/config-sync.tgz" config/sync
  "$FILES_BACKUP" "$b/files.tgz" >/dev/null
  local f
  for f in "$b"/*.tgz; do gzip -t "$f"; done
  chmod 600 "$b"/*
  echo "backup: $b"
}

# The four parts as streams, for the low-disk path. Each writes gzip data
# to standard output; the same dump and tar commands as make_backup.
part_db()     { (cd "$SITE" && vendor/bin/drush sql:dump) | gzip -c; }
part_code()   { tar -C "$SITE" -czf - "${CUSTOM_CODE[@]}"; }
part_config() { tar -C "$SITE" -czf - config/sync; }
part_files()  { "$FILES_BACKUP" -; }

# stream_put OBJECT PART: pipe PART straight into the bucket (no file, and
# gcloud holds at most one STREAM_CHUNK in memory). Prints the sha256 of
# the bytes as they were uploaded, computed on the way (tee).
stream_put() {
  local obj=$1 part=$2 h
  h=$( { "$part" | tee >(sha256sum | cut -c1-64 >&3) \
        | CLOUDSDK_STORAGE_UPLOAD_CHUNK_SIZE=$STREAM_CHUNK \
          gcloud storage cp --no-user-output-enabled - "$obj" >&2; } 3>&1 ) \
    || { log "STREAM UPLOAD FAILED: $obj" >&2; return 1; }
  [ ${#h} -eq 64 ] || { log "STREAM UPLOAD FAILED: no checksum for $obj" >&2; return 1; }
  echo "$h"
}

# stream_verify OBJECT SHA256: download OBJECT as a stream through gzip -t
# and compare its sha256 with the one taken during the upload.
stream_verify() {
  local obj=$1 want=$2 got
  got=$( { gcloud storage cat "$obj" | tee >(sha256sum | cut -c1-64 >&3) | gzip -t; } 3>&1 ) \
    || { log "VERIFY FAILED: $obj does not download as a valid gzip stream"; return 1; }
  [ "$got" = "$want" ] || { log "VERIFY FAILED: $obj sha256 $got, uploaded $want"; return 1; }
  log "streamed + verified: $obj (gzip -t ok, sha256 $want)"
}

# stream_backup FOLDER: the four parts straight to FOLDER in the bucket,
# each verified. Nothing is written to local disk.
stream_backup() {
  local dir=$1 name part h
  for name in db.sql.gz:part_db config-sync.tgz:part_config custom-code.tgz:part_code files.tgz:part_files; do
    part=${name#*:}; name=${name%%:*}
    h=$(stream_put "$dir/$name" "$part") || return 1
    stream_verify "$dir/$name" "$h" || return 1
  done
}

# keep_only B: B is verified offsite, so it becomes the only full backup
# (pre-* or weekly-*) on local disk.
keep_only() {
  local b=$1 p
  while IFS= read -r p; do
    [ -n "$p" ] && [ "$p" != "$b" ] || continue
    rm -rf -- "$p"
    log "previous local backup removed (newest is verified offsite): $p"
  done < <(local_list full)
}

# Pre-change backup ("directive ID"): writes BACKUPS/pre-ID-<timestamp>/,
# uploads it and verifies every file in the bucket (size + MD5). Only once
# the new copy is verified offsite are the OTHER local full backups
# (pre-* and weekly-*) deleted, so exactly one stays on local disk.
# OFFSITE_NO_PRUNE does not apply here. If the upload does not verify,
# nothing local is deleted and the exit status is 1.
cmd_directive() {
  local id=${1:?usage: offsite-backup.sh directive ID} b
  check_dirs "$SITE" || dir_check_failed offsite-backup
  take_lock
  b="$BACKUPS/pre-$id-$(date +%Y%m%d-%H%M%S)"
  make_backup "$b"
  if ! put_path directive "$b"; then
    log "upload problems: the new backup is not verified offsite; nothing local deleted"
    return 1
  fi
  mark_full "$BUCKET/directive/$(basename "$b")/"
  keep_only "$b"
}

# weekly_run: the scheduled backup. Same contents as a directive backup,
# in the bucket under weekly/<date>/. If less than MIN_FREE_MB would be
# left on / after it (estimated from the newest local backup), each part
# is streamed straight to the bucket and verified there instead: no local
# copy (the existing one stays), and it returns 3 so the alert says so.
# WEEKLY_TEST_STREAM=1 forces that path into test/ in the bucket and
# records nothing (for testing).
weekly_run() {
  local b est free left stamp dir
  check_dirs "$SITE" || { printf '%s' "$DIR_PROBLEMS"; return 2; }
  take_lock
  stamp=$(date +%Y-%m-%d-%H%M%S)
  est=$(du -sm "$(local_list full | head -1)" 2>/dev/null | cut -f1) || true
  est=$(( ${est:-200} * 12 / 10 + 20 ))
  free=$(( $(df -Pm / | awk 'NR==2 {print $4}') ))
  left=$(( free - est ))
  log "free on /: ${free} MB; backup about ${est} MB; would leave ${left} MB (minimum ${MIN_FREE_MB} MB)"
  if [ -n "${WEEKLY_TEST_STREAM:-}" ] || [ "$left" -lt "$MIN_FREE_MB" ]; then
    if [ -n "${WEEKLY_TEST_STREAM:-}" ]; then
      dir="$BUCKET/test/weekly-stream-$stamp"
      echo "TEST: low-disk path forced; streaming to $dir/ (nothing recorded, no local change)"
    else
      dir="$BUCKET/weekly/${stamp:0:10}"
      echo "WARNING: only ${free} MB free on /, so this backup was streamed straight to the bucket; there is no new local copy (the previous one is kept). Free up disk space."
    fi
    stream_backup "$dir" || { log "streamed backup did not verify"; return 1; }
    log "offsite only: $dir/ verified, nothing written locally"
    if [ -z "${WEEKLY_TEST_STREAM:-}" ]; then
      echo "$(date +%s) $dir/files.tgz" > "$STATUS_FILE"
      mark_full "$dir/"
    fi
    return 3
  fi
  b="$BACKUPS/weekly-$stamp"
  make_backup "$b"
  if ! put_path weekly "$b"; then
    log "upload problems: the new backup is not verified offsite; nothing local deleted"
    return 1
  fi
  log "verified in the bucket: $BUCKET/weekly/$(bucket_name weekly "$b")/"
  mark_full "$BUCKET/weekly/$(bucket_name weekly "$b")/"
  keep_only "$b"
}

# run_backup NOTE: run weekly_run, show its output, and mail the alert if
# it failed (adding NOTE) or went offsite only. Returns weekly_run's status.
run_backup() {
  local note=$1 out rc
  out=$(mktemp)
  set +e
  ( set -e; weekly_run ) 2>&1 | tee "$out"
  rc=${PIPESTATUS[0]}
  set -e
  case $rc in
    0) ;;
    3) if [ -n "${WEEKLY_TEST_STREAM:-}" ]; then log "test: no alert mailed"
       else alert "The weekly backup on $(uname -n) went OFFSITE ONLY (low disk space)." "" "$(cat "$out")"; fi ;;
    *) alert "The weekly backup on $(uname -n) FAILED (exit $rc) at $(date '+%F %T %Z')." \
             ${note:+"$note"} "The newest good backup is the one before it. Output:" "" "$(tail -n 40 "$out")" ;;
  esac
  rm -f -- "$out"
  return "$rc"
}

# cmd_weekly [--test-alert | --test-stream]: the scheduled backup, then
# the freshness check. --test-alert makes no backup and only sends the
# alert once, marked as a test. --test-stream forces the low-disk
# (streamed) path into test/ in the bucket, mails nothing, changes
# nothing local; delete the test objects afterwards.
cmd_weekly() {
  if [ "${1:-}" = "--test-alert" ]; then
    alert "TEST ONLY (offsite-backup.sh weekly --test-alert on $(uname -n), $(date '+%F %T %Z'))." \
          "No backup was made and nothing is wrong. A real alert looks like this and says what failed."
    return $?
  fi
  local rc=0
  if [ "${1:-}" = "--test-stream" ]; then
    WEEKLY_TEST_STREAM=1 run_backup "" || rc=$?
    [ "$rc" = 3 ]; return
  fi
  run_backup "" || rc=$?
  cmd_freshness || true
  [ "$rc" = 0 ] || [ "$rc" = 3 ]
}

# cmd_ensure_recent [HOURS]: for the site update (ExecStartPre). Under the
# lock, if no full backup was verified offsite in the last HOURS (24), take
# one now. If that fails, alert that the update was held and exit 1, so
# systemd does not start the update.
cmd_ensure_recent() {
  local hours=${1:-24} when=0 where="" rc=0 now
  take_lock
  now=$(date +%s)
  [ -r "$BACKUPS/.full-last" ] && read -r when where < "$BACKUPS/.full-last"
  if [ "$when" -gt 0 ] && [ $(( now - when )) -lt $(( hours * 3600 )) ]; then
    log "recent verified backup: $where from $(date -d "@$when" '+%F %T') ($(( (now - when) / 60 )) min ago); no new backup"
    return 0
  fi
  log "no full backup verified in the last ${hours} h: backing up before the update"
  run_backup "The site update was HELD (not run) because this backup failed." || rc=$?
  case $rc in
    0|3) log "backup verified; the update may run" ;;
    *) log "backup failed (exit $rc): the update is held"; return 1 ;;
  esac
}

# cmd_freshness: alert if the newest object in the bucket is older than
# STALE_DAYS, or the bucket is empty.
cmd_freshness() {
  local newest age
  newest=$(gcloud storage objects list "$BUCKET/**" --format='value(creation_time)' 2>/dev/null | sort | tail -1)
  if [ -z "$newest" ]; then
    alert "No backup at all was found in $BUCKET (checked $(date '+%F %T %Z'))."
    return 1
  fi
  age=$(( ($(date +%s) - $(date -d "$newest" +%s)) / 86400 ))
  log "newest object in the bucket: $newest ($age days old; limit $STALE_DAYS)"
  if [ "$age" -gt "$STALE_DAYS" ]; then
    alert "The newest backup in $BUCKET is $age days old (made $newest); the limit is $STALE_DAYS days." \
          "Check the weekly backup timer and its log."
    return 1
  fi
}

# Retention: objects whose custom-time (else creation time) is older than
# RETENTION_DAYS (LONG_DAYS under monthly-db/) are deleted.
cmd_retention() {
  local dry=0 now name t when age limit n=0
  [ "${1:-}" = "--dry-run" ] && dry=1
  now=$(date +%s)
  while IFS=$'\t' read -r name t when; do
    [ -n "$name" ] || continue
    [ -n "$t" ] || t=$when
    age=$(( (now - $(date -d "$t" +%s)) / 86400 ))
    case $name in monthly-db/*) limit=$LONG_DAYS ;; *) limit=$RETENTION_DAYS ;; esac
    if [ "$age" -gt "$limit" ]; then
      n=$((n + 1))
      if [ $dry -eq 1 ]; then log "(dry run) would delete $name ($age days)"
      else gcloud storage rm --no-user-output-enabled "$BUCKET/$name" && log "retention: deleted $name ($age days)"; fi
    fi
  done < <(gcloud storage objects list "$BUCKET/**" --format='value[separator="\t"](name,custom_time,creation_time)')
  log "retention: $n object(s) past their limit"
}

# Every command that writes to BACKUPS first checks that it is the real,
# writable directory the settings name.
case ${1:-} in
  put|directive) check_dirs "$BACKUPS:w" || dir_check_failed offsite-backup ;;
  weekly|ensure-recent) [ "${2:-}" = "--test-alert" ] || check_dirs "$BACKUPS:w" || {
            alert "The weekly backup on $(uname -n) did not start: directory check failed." "$DIR_PROBLEMS"
            exit 2; } ;;
esac

case ${1:-} in
  retention) shift; cmd_retention "$@" ;;
  put) shift; cmd_put "$@" ;;
  code-archive) cmd_code_archive ;;
  directive) shift; cmd_directive "$@" ;;
  weekly) shift; cmd_weekly "$@" ;;
  freshness) cmd_freshness ;;
  ensure-recent) shift; cmd_ensure_recent "$@" ;;
  verify) shift; verify "$1" "$2" && log "verified: $1" ;;
  *) sed -n '/^# Usage:/,/^# Exit status:/p' "$0"; exit 2 ;;
esac
