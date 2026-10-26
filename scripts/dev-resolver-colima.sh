#!/usr/bin/env bash
# Trial-only dev resolver: run a host-level Unbound inside the Colima VM,
# transfer the dev Incus zone from 127.0.0.1:1053, and point the bridge DHCP
# DNS at it. This is a stopgap until the NixOS host VM owns this declaratively.
#
# Usage: scripts/dev-resolver-colima.sh [env] [host]
#   env defaults to `dev`; host defaults to the env's defaultHost. The Colima
#   profile and remote are read from inventory.nix.
set -euo pipefail

env="${1:-dev}"
host="${2:-}"
[ -n "$host" ] || host="$(nix eval --raw --impure --expr "let i = import ./inventory.nix; in i.envs.${env}.defaultHost")"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"

command -v colima >/dev/null || {
  echo "colima is not installed" >&2
  exit 1
}
command -v jq >/dev/null || {
  echo "jq is not installed" >&2
  exit 1
}

profile="$(nix eval --raw --impure --expr "let i = import ./inventory.nix; in i.envs.${env}.hosts.${host}.colimaProfile")"
remote="$(nix eval --raw --impure --expr "let i = import ./inventory.nix; in i.envs.${env}.hosts.${host}.remote")"
zone="$(nix eval --raw --impure --expr "let i = import ./inventory.nix; in i.envs.${env}.zone")"
bridge="$(nix eval --raw --impure --expr "let i = import ./inventory.nix; in i.envs.${env}.hosts.${host}.bridge")"

vmip="$(colima status --profile "$profile" --json 2>/dev/null | jq -r '.ip_address // empty')"
[ -n "$vmip" ] || {
  echo "colima profile '$profile' is not running" >&2
  exit 1
}

gateway="$(colima ssh --profile "$profile" -- sh -c "ip route | awk '/^default/ {print \$3; exit}'" | tr -d '\r')"

conf="$(mktemp "${TMPDIR:-/tmp}/unbound-dev.XXXXXX")"
trap 'rm -f "$conf"' EXIT
cat >"$conf" <<EOF
server:
    interface: ${vmip}
    do-ip6: no
    access-control: 10.60.0.0/24 allow
    access-control: 192.168.64.0/24 allow
    domain-insecure: "${zone}."

auth-zone:
    name: "${zone}."
    primary: 127.0.0.1@1053
    zonefile: "/var/lib/unbound/${zone}.zone"
    for-downstream: yes

forward-zone:
    name: "."
    forward-addr: ${gateway}
    forward-addr: 1.1.1.1
EOF

echo "==> install/configure Unbound in $profile ($vmip)"
colima ssh --profile "$profile" -- sh -c 'command -v unbound >/dev/null 2>&1' ||
  colima ssh --profile "$profile" -- sh -c 'sudo apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq unbound'

cat "$conf" | colima ssh --profile "$profile" -- sh -c \
  'sudo tee /etc/unbound/unbound.conf.d/99-dev.conf >/dev/null && sudo mkdir -p /var/lib/unbound && sudo chown unbound:unbound /var/lib/unbound && sudo unbound-checkconf'

# Drop the cached zonefile so Unbound transfers the current zone instead of
# serving the last copy until its refresh timer fires.
colima ssh --profile "$profile" -- sh -c \
  "sudo rm -f /var/lib/unbound/${zone}.zone && sudo systemctl enable unbound >/dev/null 2>&1; sudo systemctl restart unbound"

echo "==> point $bridge DHCP DNS at $vmip"
INCUS_REMOTE="$remote" incus network set "$bridge" "dns.nameservers=$vmip"
INCUS_REMOTE="$remote" incus network set "$bridge" "dns.zone.forward=$zone"

echo "==> verify"
soa="$(dig +short "@$vmip" "$zone" SOA | head -1)"
[ -n "$soa" ] || {
  echo "dev resolver did not answer $zone SOA; check 'journalctl -u unbound' in the VM" >&2
  exit 1
}
printf '  %s SOA: %s\n' "$zone" "$soa"
printf '  mosquitto.%s -> %s\n' "$zone" "$(dig +short "@$vmip" "mosquitto.$zone" | head -1)"
echo "dev resolver ready"
