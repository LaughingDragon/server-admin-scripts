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
# mail-with-fallback.sh: send an alert through Drupal's own mail setup, or
# straight through msmtp when Drupal is the thing that is broken.
#
# Purpose:      Server alerts should use the same mail account as the site,
#               so they are configured once. But "the site is down" is
#               exactly when Drupal cannot send. This tries Drupal first
#               (drush, the site's mail system, e.g. SMTP) and falls back to
#               msmtp with the same mail account, so the alert does not
#               depend on Drupal booting.
# Requirements: bash, drush in the site's vendor/bin, msmtp, sudo rights to
#               run drush as the web server user. The msmtp fallback uses
#               the system msmtp config, /etc/msmtprc (with msmtp-mta, the
#               same file the system sendmail uses), so the SMTP password
#               lives in one place and never in this script. Keep that file
#               owner root, group msmtp, mode 640, and run this script as
#               root or as an account in the msmtp group, for example:
#                   defaults
#                   auth on
#                   tls on
#                   tls_starttls off
#                   account alerts
#                   host smtp.example.com
#                   port 465
#                   user alerts@example.com
#                   password "..."
#                   from alerts@example.com
#                   account default : alerts
#               The recipient is ALERT_TO in SITE_CONF, so no address lives
#               in this script.
# Tested on:    Debian 13.
# Set the values in the settings block, or in /etc/astrolabe/
# mail-with-fallback.conf (see "Config file" below), before use.
#
# Usage:        mail-with-fallback.sh "Subject" < body.txt
#               SITE_MAIL_VIA=msmtp mail-with-fallback.sh ...   skip Drupal (to test)
#               Drupal is asked as WEB_USER (through sudo); msmtp runs as
#               the caller, which must be able to read the msmtp config.
#               It prints which way the mail went.
# Exit status:  0 sent, 1 both ways failed (or no ALERT_TO).

set -uo pipefail

# ---- Settings -------------------------------------------------------------
SITE=/var/www/example                    # Drupal project root (holds vendor/)
SITE_CONF=/etc/astrolabe/site.conf       # holds ALERT_TO=admin@example.com
MSMTPRC=""                               # optional: a separate msmtp config file;
                                         # empty = the system config, /etc/msmtprc
MSMTP_ACCOUNT=""                         # optional: an account in that file;
                                         # empty = its default account
WEB_USER=www-data                        # the web server account
FROM_NAME="Example site"                 # sender name if Drupal's SMTP settings have none
MSMTP_FROM_NAME="Example server"         # sender name on the msmtp path
# ---------------------------------------------------------------------------

# ---- Config file ----------------------------------------------------------
# Your values go in /etc/astrolabe/mail-with-fallback.conf (SCRIPTS_CONFIG_DIR changes
# the folder), in the same NAME=value form as the settings above, which
# it overrides. It is read as bash, so the script refuses it unless root
# owns it and nobody else can write it.
SCRIPTS_CONF="${SCRIPTS_CONFIG_DIR:-/etc/astrolabe}/mail-with-fallback.conf"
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

subj=${1:?usage: mail-with-fallback.sh SUBJECT < BODY}
body=$(cat)

# Only drush runs as the web server user; msmtp runs as the caller, which
# can read the system msmtp config (root, or the msmtp group).
AS_WEB=()
[ "$(id -un)" = "$WEB_USER" ] || AS_WEB=(sudo -u "$WEB_USER")

TO=$(sed -n 's/^ALERT_TO=\([^[:space:]]*\)[[:space:]]*$/\1/p' "$SITE_CONF" 2>/dev/null | head -n1)
if [ -z "$TO" ]; then
  echo "MAIL FAILED: no ALERT_TO in $SITE_CONF: $subj" >&2
  exit 1
fi

# The site folder must be the real directory the settings name. If it is
# not, Drupal is not asked; the mail goes straight through msmtp with the
# problem added, because an alert that is never sent helps nobody.
if ! check_dirs "$SITE"; then
  logger -t mail-with-fallback -p user.err "directory check failed, using msmtp: $(printf '%s' "$DIR_PROBLEMS" | tr '\n' ';')" 2>/dev/null || true
  SITE_MAIL_VIA=msmtp
  body="$body

(mail-with-fallback.sh: sent through msmtp because the directory check
failed: $DIR_PROBLEMS)"
fi

via_drupal() {
  local b64_subj
  b64_subj=$(printf '%s' "$subj" | base64 -w0)
  # The PHP is in single quotes on purpose: the shell must not expand its
  # $variables. Only the base64 subject and the names are spliced in. The
  # body comes in on standard input: as an argument, a long one (a large
  # report) would pass the kernel's 128 KB limit for one argument.
  # shellcheck disable=SC2016
  printf '%s' "$body" | timeout 120 "${AS_WEB[@]}" "$SITE/vendor/bin/drush" --root="$SITE" php:eval '
    $to = "'"$TO"'";
    $from = \Drupal::config("system.site")->get("mail");
    $name = \Drupal::config("smtp.settings")->get("smtp_fromname") ?: "'"$FROM_NAME"'";
    $m = [
      "id" => "site_mail", "module" => "update_site", "key" => "site_mail",
      "to" => $to, "from" => $from, "reply-to" => $from, "langcode" => "en", "params" => [],
      "subject" => base64_decode("'"$b64_subj"'"),
      "body" => stream_get_contents(STDIN),
      "headers" => [
        "MIME-Version" => "1.0",
        "Content-Type" => "text/plain; charset=UTF-8",
        "Content-Transfer-Encoding" => "8bit",
        "From" => "$name <$from>",
        "Sender" => $from, "Return-Path" => $from,
      ],
    ];
    $sys = \Drupal::service("plugin.manager.mail")->getInstance(["module" => "update_site", "key" => "site_mail"]);
    if (!$sys->mail($m)) { throw new \RuntimeException("Drupal mail FAILED"); }
  ' >/dev/null
}

via_msmtp() {
  {
    printf 'From: %s <%s>\n' "$MSMTP_FROM_NAME" "$TO"
    printf 'To: %s\n' "$TO"
    printf 'Subject: %s\n' "$subj"
    printf 'Date: %s\n' "$(date -R)"
    printf 'MIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n\n'
    printf '%s\n' "$body"
  } | timeout 120 msmtp "${msmtp_args[@]}" "$TO"
}
msmtp_args=()
[ -n "$MSMTPRC" ] && msmtp_args+=(--file="$MSMTPRC")
[ -n "$MSMTP_ACCOUNT" ] && msmtp_args+=(--account="$MSMTP_ACCOUNT")

if [ "${SITE_MAIL_VIA:-}" != "msmtp" ]; then
  if via_drupal 2>/dev/null; then
    echo "mail sent through Drupal SMTP: $subj"
    exit 0
  fi
  echo "Drupal could not send; trying msmtp"
fi
if via_msmtp; then
  echo "mail sent through msmtp: $subj"
  exit 0
fi
echo "MAIL FAILED both ways: $subj" >&2
exit 1
