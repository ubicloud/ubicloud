# Bringing up the Agentic PG lab on a fresh host

A runbook for standing up the whole `agentic-pg.labs.ubicloud.app` lab from
scratch on a new Hetzner bare-metal host, on the `agentic-pg` branch.

## What Agentic PG is

A Ubi Labs experiment: a real PostgreSQL database the moment you connect to it —
no sign-up, no provisioning wait, no cleanup — aimed at AI agents, tests, and
throwaway work. Each database ("ember") is a cloud-hypervisor micro-VM restored
from a snapshot in well under a second, costing nothing while paused, reached
through a Postgres gateway that routes by the name in the TLS SNI. The design is
to run thousands of instant, dense, disposable databases on a host rather than
one big always-on instance. Live at `agentic-pg.labs.ubicloud.app`. The data
model, progs, and findings are in `doc/postgres_ember_status.md` and
`scripts/postgres_ember_spikes/FINDINGS.md`.

## What has been done on this branch so far

So the parallel agent has context for what exists and what is in flight:

- **The core lab** — ember micro-VMs, templates, warm pool, the anonymous API,
  the gateway, DNS, and the Caddy page — is built, tested, and running
  (`doc/postgres_ember_status.md`).
- **Density and performance work** — spikes measuring how many embers fit a
  host and what caps creates (`scripts/postgres_ember_spikes/FINDINGS.md`).
- **Abuse handling** — request/connection logging, per-address bans
  (manual + automatic burst bans), and a ban page, after the public API was
  probed.
- **On-host gateway (current, this doc's model)** — the gateway was moved off a
  separate proxy VM onto the ember host and the IPsec hop dropped, which roughly
  doubled write throughput (benchmarks put the lab ahead of Neon and Supabase on
  co-located sustained writes). `POSTGRES_GATEWAY_ON_HOST=true`.
- **Per-database source allow list** — a database can be locked to known source
  networks; the gateway blackholes everyone else (for Stacksync's "private
  database" ask). See step 8.
- **In flight / deferred** — decoupling the wildcard cert/DNS from the load
  balancer (see §5 caveats); a true "no public endpoint" private mode; locality
  routing for multiple hosts.

This is the **on-host-gateway** model (`POSTGRES_GATEWAY_ON_HOST=true`): the
gateway runs on the ember host itself, with no proxy VM and no IPsec. For the
underlying ember/template/host mechanics in more depth, read
`doc/postgres_ember_deploy.md` first — this doc only covers what the lab adds on
top and where it diverges from that doc (steps 6–7 there describe the older
mesh/replica gateway, which this lab no longer uses).

Related reading: `labs/README.md` (the serving layer and parent-zone DNS),
`doc/postgres_ember_status.md` (what exists and the known-bad list),
`scripts/postgres_ember_spikes/FINDINGS.md` (the measurements behind the
defaults).

## What you start with vs. what you build

Assumed already provided (loom sets these up, as in the first lab):

- A **control-plane VM** running the `agentic-pg` branch: PostgreSQL with
  `clover_development` migrated, and `ubicloud-web` + `ubicloud-respirate`
  systemd services. Everything below is driven from this VM (`cd ubicloud &&
  ~/.local/bin/mise exec -- bundle exec ruby ...`, or `./bin/pry`).
- **Hetzner Robot credentials** and the rescue-system SSH key in `.env.rb`
  (`HETZNER_USER`, `HETZNER_PASSWORD`, `HETZNER_SSH_PRIVATE_KEY`,
  `HETZNER_SSH_PUBLIC_KEY`) — development only.
- A **fresh Hetzner dedicated host** (Robot server) to reimage and hand to the
  lab. It runs embers and nothing else.
- The `ns1.labs.ubicloud.app` DNS server and the `labs.ubicloud.app` /
  `agentic-pg.labs.ubicloud.app` NS delegation in the parent `ubicloud.app`
  zone already exist (see `labs/README.md` → "DNS in the parent zone"). If this
  is a brand-new lab identity you also create the DNS server (step 4).

You build: the ember host, the template, the DNS zone, the on-host gateway, the
Caddy page, and a smoke test.

## Architecture in one paragraph

A client resolves `<name>.agentic-pg.labs.ubicloud.app` → the **ember host's
IP** (an `A`/`AAAA` record the gateway owns) and connects on `:5432`. The
gateway, running **on that host**, reads the ember id from the TLS SNI, asks the
control plane which slot it is, and dials the ember **locally** (the host routes
the slot address into its namespace; no tunnel). The lab page at the zone apex
is served by Caddy on the control-plane VM, which also proxies `/postgres-ember`
(anonymous API) and `/internal` (gateway API) to the app on `127.0.0.1:9292`.

## 1. Configuration (`.env.rb` on the control plane)

```
EMBER_SERVICE_PROJECT_ID             the project owning the fleet + anon embers
DNS_SERVICE_PROJECT_ID               the project owning the DNS zone (same is fine)
POSTGRES_GATEWAY_HOSTNAME_SUFFIX     agentic-pg.labs.ubicloud.app
POSTGRES_EMBER_INTERNAL_API_URL      https://agentic-pg.labs.ubicloud.app
BASE_URL                             https://agentic-pg.labs.ubicloud.app
POSTGRES_GATEWAY_TOKEN_SECRET        random; the gateway mints HS256 with it
POSTGRES_GATEWAY_ON_HOST             true          # <-- on-host gateway model
POSTGRES_GATEWAY_BINARY_URL          http://<ember-host-ip>:8099/postgres-gateway-ember.tar.gz
ACME_DIRECTORY                       https://acme-v02.api.letsencrypt.org/directory
POSTGRES_EMBER_CLAIMS                false
EMBER_DORMANT_TTL_SECONDS            600
POSTGRES_EMBER_IDLE_TIMEOUT_SECONDS  60
EMBER_POOL_TARGET                    4
IP_FROM_HEADER                       X-Real-IP
ALLOW_WEB_SSH                        true          # create/resume/pause SSH to host inside the request
POSTGRES_EMBER_FEEDBACK_WEBHOOK_URL  the Slack webhook (optional; never commit it)
```

After any code sync to the control plane: `bundle install` then restart
`ubicloud-web` and `ubicloud-respirate`. (A missing gem silently crash-loops
respirate — strands look stuck at a stale label with nothing deploying. If that
happens, check `journalctl -u ubicloud-respirate` for `GemNotFound`.)

## 2. Reimage and register the host as an ember host

Reimage the Robot server and register it the way the metal e2e path does, then
bring it up with `accepts_embers: true` (this is the ordinary host bring-up with
the VM-only parts left out: no hugepages, slots instead of VMs). See
`doc/postgres_ember_deploy.md` §3 for the detail.

```ruby
Prog::Vm::HostNexus.assemble(
  host_address, accepts_embers: true,
  vhost_block_backend_version: "v0.6.0",     # >= v0.6.0 (start_autofetch RPC)
  default_boot_images: %w[postgres-cell-root-18 postgres-cell-pgdata-18],
  provider_name:, server_identifier:,        # Hetzner Robot identifiers
)
```

Watch until `vm_host.strand.label == "wait"` **and** `vm_host.reload.cpu_signature`
is set (x86 restore checks CPUID against the snapshot's host, so nothing is
placeable until the signature is known). Slots are rebuilt after every reboot.

Host prep worth knowing (HostNexus does the equivalent; `scripts/postgres_ember_spikes/prep_host.sh`
is the manual version): embers use `shared=on` non-hugepage memory, so the host
must **not** park RAM in the 1 GiB hugepage pool; and `memory_restore_mode=ondemand`
needs `vm.unprivileged_userfaultfd=1`.

## 3. Boot images + build a template

Both images come from the `postgres-vm-images` ember workflow. If not in
`default_boot_images` above:

```ruby
%w[postgres-cell-root-18 postgres-cell-pgdata-18].each { vm_host.download_boot_image(it) }
```

Then build the template (names are `<image>-<version>` as the host keeps them):

```ruby
Prog::Ember::TemplateNexus.assemble(
  location_id: vm_host.location_id, cpu_signature: vm_host.ember.cpu_signature,
  workload: "postgres", version: "18",
  root_image: "postgres-cell-root-18-20260925.1.0",
  data_image: "postgres-cell-pgdata-18-20260925.1.0",
)
```

Wait for `EmberTemplate.first.state == "ready"` (~a minute).

## 4. DNS zone + server (if not already present)

The suffix must be a `DnsZone` owned by `DNS_SERVICE_PROJECT_ID`, served by a
`DnsServer` (knot) and delegated to it from `ubicloud.app`.

```ruby
# zone
zone = DnsZone.create(project_id: Config.dns_service_project_id,
  name: "agentic-pg.labs.ubicloud.app")
# a server to host it, if ns1 does not already serve this zone
Prog::DnsZone::SetupDnsServerVm.assemble(...)   # see prog/dns_zone/setup_dns_server_vm.rb
```

Confirm `DnsZone[name: "agentic-pg.labs.ubicloud.app"].dns_servers` includes
`ns1.labs.ubicloud.app`, and that the parent `ubicloud.app` zone has the `NS`
record pointing `agentic-pg.labs.ubicloud.app` → `ns1`. The gateway's wildcard
certificate is issued by DNS-01 in **this** zone, so it must resolve publicly
before the cert will issue.

## 5. The on-host gateway

### 5a. Serve the gateway binary the host can fetch

The on-host gateway installs the binary from `POSTGRES_GATEWAY_BINARY_URL`. In
the lab this is a plain file server on the ember host itself; for a real deploy
point it at a GitHub release instead. Build the binary from the
`ubicloud/postgres-gateway` repo with this branch's patch applied
(`scripts/postgres_ember_spikes/postgres-gateway-ember.patch`), then on the
ember host:

```bash
# on the ember host, with the built binary at /root/postgres-gateway
mkdir -p /root/gwserve
tar -czf /root/gwserve/postgres-gateway-ember.tar.gz -C /root postgres-gateway
cd /root/gwserve && setsid python3 -m http.server 8099 >/dev/null 2>&1 < /dev/null &
curl -fsS -o /dev/null -w "%{http_code}\n" http://<host-ip>:8099/postgres-gateway-ember.tar.gz   # expect 200
```

The tarball must contain a single `postgres-gateway` executable at its root
(it is extracted into `/postgres-gateway/`). Rebuild the tarball and
`incr_reconfigure` the host gateway (below) whenever the binary changes.

### 5b. Assemble the gateway

```ruby
Prog::Postgres::GatewayNexus.assemble(location_id)
```

With `POSTGRES_GATEWAY_ON_HOST=true` this:

- creates the load balancer **only to issue the wildcard certificate** by
  DNS-01 (it has no replicas and serves no traffic);
- for each `accepts_embers` host, runs `Prog::Postgres::GatewayHostNexus`,
  which installs the binary + the LB's wildcard cert on the host, runs it on
  `:5432`, marks the host serve-ready, and **publishes `*.<suffix>` A → the
  host's IP**.

Wait until `Strand[PostgresGatewayHost.first.id].label == "wait"`,
`systemctl is-active postgres-gateway` on the host is `active`, and
`curl http://127.0.0.1:8453/health` returns `"ok":true`.

To redeploy the binary after a rebuild: refresh the tarball (5a) then
`PostgresGatewayHost.first.incr_reconfigure`.

### Caveats to know going in

- **DNS record ownership.** The LB still has `custom_hostname=*.<suffix>` with
  zero VMs, and its `rewrite_dns_records` can clobber the host's A record if it
  fires. The clean fix (not yet done) is to issue the wildcard cert via
  `CertNexus` directly and drop the LB from the gateway. Until then, if the
  wildcard stops resolving to the host, re-run the host gateway's publish
  (`incr_reconfigure`) and check `DnsZone[...].records_dataset` for a stale
  record.
- **IPv4 only, single host.** `publish_dns` writes an `A` record only, and the
  model is single-host (every ember is local). Cross-host serving (locality
  routing / per-ember DNS) is explicitly out of scope — fine for one host.
- **"Ready" reuse.** The host counts as placeable via `tunnel_pushed_at`
  (the mesh era's "ready" flag), which `GatewayHostNexus` sets when the gateway
  is healthy. If placement returns `NoCapacity` with a healthy gateway, check
  `PostgresGatewayHost.ready.count`.

## 6. The warm pool (optional)

```ruby
Prog::Ember::Pool.assemble(location_id, workload: "postgres")
```

Blanks pre-restored against fresh volumes; a claim becomes a password change
(~186 ms) instead of a cold restore (~1.1 s). Nothing breaks without it.

## 7. The Caddy lab page

The page and the proxy config are in `labs/`. Deploy with:

```bash
labs/deploy.sh ubi@<control-plane-vm> agentic-pg.Caddyfile agentic-pg.labs.ubicloud.app
```

`deploy.sh` validates as the `caddy` user (validating as root creates a
root-owned access log Caddy then cannot open) and reloads. The Caddyfile
proxies `/postgres-ember` and `/internal` to `127.0.0.1:9292` and serves the
page at the apex. The apex `A`/`AAAA` points at the control-plane VM.

## 8. Smoke test

```ruby
g = PostgresEmberOperations.create(project_id: Config.ember_service_project_id,
  location: Location[Location::HETZNER_FSN1_ID], host_label: "smoke", password: "SmokePw12345678")
```

Then from anywhere:

```bash
psql "postgres://postgres:SmokePw12345678@smoke.agentic-pg.labs.ubicloud.app/postgres?sslmode=require" -c "select 1"
```

Or test create-on-connect (no API call): connect to a name nobody has taken and
it is created with the password you gave. Destroy the smoke ember afterwards
(`PostgresEmber.where(host_label: "smoke").first.incr_destroy`).

### Per-database source allow list

A database can be locked to source networks at create time
(`allowed_cidrs: ["203.0.113.0/24", ...]`) or via
`POST /postgres-ember/<id>/allowed-cidrs`. The gateway **blackholes** (closes
with no reply) connections from outside the list, so a locked-down database
looks like no database at all. An empty list is the default (open). Note the
gateway caches routes, so an allow-list *change* takes effect on the next route
refresh, not instantly.

## Operating notes

- **Drain a host:** `vm_host.incr_drain_embers` (pauses running embers, stops
  placement); re-enable with `vm_host.update(allocation_state: "accepting")`.
- **Retire a template:** `postgres_ember_template.incr_destroy`.
- **Destroyed/leftover state:** this is a lab host — nothing archives detached
  volumes, and the whole host is disposable.
- **After a host reboot:** slots and taps are rebuilt automatically; if VMs
  lost disk keys, follow with `vm_host.incr_reboot`.
