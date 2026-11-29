#!/bin/sh
# Publish a labs site and its Caddy configuration to the machine that serves it.
#
#   labs/deploy.sh ubi@<labs web VM> Caddyfile labs.ubicloud.app
#   labs/deploy.sh ubi@<agentic-pg control plane VM> agentic-pg.Caddyfile agentic-pg.labs.ubicloud.app
set -eu

target="${1:?usage: labs/deploy.sh user@host caddyfile site...}"
caddyfile="${2:?usage: labs/deploy.sh user@host caddyfile site...}"
shift 2
here="$(cd "$(dirname "$0")" && pwd)"

empty="$(find "$here/site" -type f -empty)"
if [ -n "$empty" ]; then
  echo "refusing to publish empty files:" >&2
  echo "$empty" >&2
  exit 1
fi

for site in assets "$@"; do
  rsync -rlt --delete --chmod=D755,F644 "$here/site/$site/" "$target:/srv/labs/$site/"
done
scp -q "$here/$caddyfile" "$target:/tmp/Caddyfile"
scp -q "$here/site-defaults.caddy" "$target:/tmp/site-defaults.caddy"
# Validated as the user that runs it: validating opens the log files, and
# one created by root is one Caddy cannot write to.
ssh "$target" 'sudo -u caddy -H caddy validate --adapter caddyfile --config /tmp/Caddyfile >/dev/null &&
  sudo install -m 644 /tmp/site-defaults.caddy /etc/caddy/site-defaults.caddy &&
  sudo install -m 644 /tmp/Caddyfile /etc/caddy/Caddyfile &&
  sudo systemctl reload caddy'
