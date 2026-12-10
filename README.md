# Server admin scripts

These are the scripts that keep my website running. They back it up, update it every week, roll it back when an update breaks something, and tell me when it goes down. They run on my own server every day, and the copy here is the same file my server runs.

I wrote them for a Drupal site on Debian, but most of them work for any site on a Debian or Ubuntu server.

Each script has a write-up on my site explaining what it does and why: https://liampward.is-a.dev/code

## What's here

- `linux/` scripts for the server: off-site backups, outage alerts, apt locks and bug holds, the update report mail.
- `drupal/` scripts for a Drupal site: the safe weekly update, file and config backups, the stray-file scan, alert mail.
- `examples/` one settings file per script. Copy it to `/etc/astrolabe/<script>.conf` and change the values.
- `systemd/` example units and timers for the weekly update and the outage check.

## Using them

Read the top of each script before you run it. It says what the script needs, what it changes, and what each exit code means. Every setting has an example value at the top of the script, and the settings file in `/etc/astrolabe/` overrides it, so you never have to edit the script itself. The settings file must belong to root and must not be writable by anyone else, or the script will refuse it.

Try them on a test server first. They run commands as root, and the update script changes your site.

## Licence

GNU General Public License v3.0 or later. See `LICENSE`.
