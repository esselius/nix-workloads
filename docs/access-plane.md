# Access plane: workload and dev side

**Status:** direction agreed 2026-12-18; **not implemented yet**. Tracking epic:
`nix-workloads-lat` (`nix-workloads-lat.1` dev split DNS, `.2` scoped resolver
and `ext.dev` ingress). Host design and decisions:
[`nix-homelab-hosts/docs/access-plane.md`](https://github.com/esselius/nix-homelab-hosts/blob/main/docs/access-plane.md)
(beads epic `homelab-akq`).

## Goals

- Keep **internal service names** on `int.esselius.dev` (dev:
  `int.dev.esselius.dev`) for service-to-service traffic. Guests never use
  client-facing names for dependencies.
- Move **client access** to `ext.esselius.dev` (dev:
  `ext.dev.esselius.dev`), a wildcard pointing at the host/dev VIP. `ext` is
  VPN/LAN-only and not publicly delegated.
- Serve generated zones from one source, with no Incus AXFR and no dependency
  on the default host (`nix-homelab-hosts` mirrors the split resolvers on both
  hosts).
- Keep Colima as the dev host, but make dev access resolve through DNS:

  | Current (trial) | Target |
  |---|---|
  | `scripts/dev-resolver-colima.sh` AXFRs the dev Incus zone from `127.0.0.1:1053` | generated `int.dev.esselius.dev` + `ext.dev.esselius.dev` zones served by Unbound in the VM |
  | `dev-access-up` writes a managed `/etc/hosts` block for `*.dev.int.esselius.dev` | macOS scoped resolver `/etc/resolver/ext.dev.esselius.dev` → dev VM address |
  | dev `edge` is an SNI passthrough with no client DNS | dev `edge` routes `*.ext.dev.esselius.dev` → `*.int.dev.esselius.dev` |

## What stays where

- **`inventory.nix`** remains the source of the service catalog: service
  `ip` (last octet), `dns` aliases, `https`, `lan`, per-env hosts/placement.
  The internal zone is generated from this catalog (`ipFor` etc.). The host
  repo must not copy service addresses into its `site.nix`; the exact
  transport between repos (generated zone artifact emitted by
  `nix-workloads`, or a shared site-data flake) is decided with the host
  `homelab-akq.2` task.
- **`int` records** are the catalog's A/CNAME records plus the
  `_mqtt._tcp` SRV record currently living in the host's `modules/site.nix`.
  Move that SRV record into the catalog so the generator emits it.
- **`ext` records** are host-side (wildcard → VIP); workloads do not publish
  `ext` names themselves. The host ingress maps an `ext` name to the
  `int` service.
- **Dev trust** remains separate (`certs/dev/`, dev step-ca, dev-only age
  key); nothing about the access plane mixes production secrets or trust
  into dev.

## Dev topology

- Dev stays on Colima. The **dev VIP is the Colima VM address** (e.g. the
  value from `colima status --json .ip_address`); there is no keepalived/VRRP
  in dev because there is one VM. The Mac already has a connected route to
  that address, so no route into `10.60.0.0/24` or `10.61.0.0/24` is added
  (macOS/vmnet + WireGuard issue).
- **Zones:**
  - `int.dev.esselius.dev`: dev service A/CNAME/SRV, served only to the dev
    VM and guests (access view refuses it).
  - `ext.dev.esselius.dev`: wildcard `*` → dev VM address; served by the dev
    access resolver. VPN/LAN-only, not delegated public.
- **Resolver:** `scripts/dev-resolver-colima.sh` installs/updates Unbound in
  the Colima VM and writes the generated `int.dev` and `ext.dev` zones
  instead of AXFRing the Incus zone. The bridge `dns.nameservers` points at
  the VM resolver so guests resolve `int.dev`. Use the same view/instance
  choice as the host (`homelab-akq.3`).
- **Mac resolver:** manage `/etc/resolver/ext.dev.esselius.dev` pointing at
  the dev VM resolver; `dev-access-down` removes it. Resolve a sample name
  with `dig`/`dscacheutil` and verify no managed `/etc/hosts` dev block
  remains. `int.dev` stays guest-only unless explicitly needed on the Mac.
- **Dev ingress (`guests/edge` + `terraform/edge`):** the SNI ingress stays in
  the dev VM and is published on the VM address through the existing Incus
  `proxy` device. Route `*.ext.dev.esselius.dev` to
  `*.int.dev.esselius.dev:443` (or terminate TLS with a dev wildcard from the
  dev CA and proxy internally), matching the production ingress choice.
- **No route:** `ENV=dev task deploy` continues to jump through the VM
  (`ProxyJump`); the Mac never gets a route into the dev subnets.

## Guest resolver wiring

- Guests should use the **local host's internal resolver**, not the env
  default host's resolver; both hosts serve the generated `int` zone
  independently. This is the guest slice of
  [`nix-workloads-93o`] (host slice `homelab-7dg.9`): update
  `modules/local.nix`/`inventory.nix` comments and wire the per-host/internal
  resolver when the host split lands, then test with the default-host resolver
  unavailable.

## Migration

Clients use only `ext` names behind the VIP, so moving a workload does not
change client configuration or access DNS. Internal records may change unless
the optional shared VXLAN backplane (`homelab-akq.8`) keeps internal IPs
stable; the ingress resolves internal names at request time. Moving a workload
still means copying its instance/volumes and updating Terraform placement;
copy-based migration preserves the rootfs, SSH host key, sops age key and
service state (see [`nix-workloads-4xa`]).

## Implementation tasks

- `nix-workloads-lat.1` — **Dev split DNS**: replace AXFR with generated
  `int.dev`/`ext.dev` zones, Unbound views/instances, bridge DNS, Taskfile
  `dev-resolver`/`dev-dns-refresh`/`dev-status`, docs.
- `nix-workloads-lat.2` — **Dev access**: macOS scoped resolver replacing the
  `/etc/hosts` block, `ext.dev` edge ingress routing, `dig`-based
  `dev-access-status`, docs. Depends on `.1`.

Related: `nix-workloads-93o` (guest resolver wiring), `nix-workloads-mqk`
(networking docs — the current per-host-subnet/VPN-routed claims become
historical once this lands), `nix-workloads-4xa` (stateful move rehearsal),
host epic `homelab-akq`.

## Verification checklist

- `dig @<dev VM IP> service.ext.dev.esselius.dev` → dev VM address.
- The Mac resolves `home-assistant.ext.dev.esselius.dev` (or another sample
  name) through the scoped resolver with **no** `/etc/hosts` entry and no
  route into `10.60/10.61`.
- `dig @<dev VM IP> int.dev.esselius.dev` is refused for the access view;
  dev guests resolve `*.int.dev.esselius.dev` through the VM resolver.
- `ENV=dev task check`, `task dev-status`, `task dev-check` pass; `dev-access-down`
  removes the resolver file.
- `nix-workloads` zone/catalog checks cover `ext` wildcard → VIP and `int`
  records from inventory; no service IPs duplicated in the host repo.

## Open decisions

- Zone data transport between `nix-workloads` and `nix-homelab-hosts`
  (`homelab-akq.2`).
- Dev ingress TLS: terminate with a dev wildcard vs continue SNI passthrough;
  keep it aligned with the host ingress choice (`homelab-akq.5`).
- Whether `int.dev` needs to resolve on the Mac at all (default: guest-only).
