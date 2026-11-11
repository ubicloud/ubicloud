# Ubi Labs

Experiments Ubicloud runs in public before they are products, at
<https://labs.ubicloud.app>. Each lab has its own subdomain and its own
control plane, and publishes only the parts of it the lab needs.

```
site/labs.ubicloud.app/             the index of active labs
site/<lab>.labs.ubicloud.app/       one directory per lab, with an llms.txt
                                    for agents where the lab is meant for them
site/assets/                        shared styles, fonts, logo
Caddyfile                           labs.ubicloud.app, on the labs web VM
<lab>.Caddyfile                     a lab, on the machine that serves it
site-defaults.caddy                 what every site's block imports
deploy.sh                           publish a site and its Caddyfile
```

To add a lab: give it a directory under `site/`, a card on the index, and a
Caddyfile that routes only the paths it publishes, on whichever machine
serves it.

## Agentic Postgres

`agentic-pg.labs.ubicloud.app` is a zone of its own, delegated to a DNS server
its control plane runs (`ns1.labs.ubicloud.app`), so the control plane keeps
its records: the page at the apex, and `*.agentic-pg.labs.ubicloud.app` at the
Postgres gateways, with a wildcard certificate it gets from Let's Encrypt over
DNS-01 in the same zone.

The lab is served from its control plane's own VM, where Caddy serves the
page and proxies three things to the control plane on `127.0.0.1:9292`:

- `/postgres-ember` and below: the anonymous API, including the lookup the
  page uses, presented to the control plane as its api host;
- `/internal/`: the gateways' API, which needs their signed token;
- nothing else. The console is not published, and claiming is turned off
  (`POSTGRES_EMBER_CLAIMS=false`).

The control plane's settings for it:

```
POSTGRES_GATEWAY_HOSTNAME_SUFFIX  agentic-pg.labs.ubicloud.app
POSTGRES_EMBER_INTERNAL_API_URL   https://agentic-pg.labs.ubicloud.app
BASE_URL                          https://agentic-pg.labs.ubicloud.app
POSTGRES_EMBER_CLAIMS             false
EMBER_DORMANT_TTL_SECONDS         600
POSTGRES_EMBER_IDLE_TIMEOUT_SECONDS 60
DNS_SERVICE_PROJECT_ID            the ember service project, which owns the zone
ACME_DIRECTORY                    https://acme-v02.api.letsencrypt.org/directory
IP_FROM_HEADER                    X-Real-IP
POSTGRES_EMBER_FEEDBACK_WEBHOOK_URL the Slack webhook the page's feedback goes to
```

## DNS in the parent zone

In `ubicloud.app`, all DNS-only (not proxied; the gateway speaks PostgreSQL,
not HTTP):

| Name | Type | Value |
|---|---|---|
| `labs.ubicloud.app` | A / AAAA | the web VM |
| `ns1.labs.ubicloud.app` | A / AAAA | the DNS server VM |
| `agentic-pg.labs.ubicloud.app` | NS | `ns1.labs.ubicloud.app` |
