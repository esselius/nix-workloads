#!/usr/bin/env bash
# Layer-2 interaction checks (bead nix-workloads-udk): assert deployed-guest
# BEHAVIOUR, not just systemd state (that is scripts/verify-guest.sh). The
# checks run inside the guest over the incus remote, so they only need incus
# access - no mosquitto client, HA token or host-side credentials on the
# invoking machine.
#
# Services without a case here exit 0 with a note: new guests opt in by
# adding a case. Nothing here is destructive in homelab: the one intrusive
# check (broker restart for persistence) is dev-only.
#
# Usage: scripts/interaction-check.sh <env> <workload>
set -euo pipefail

env="${1:?usage: $0 <env> <workload>}"
name="${2:?usage: $0 <env> <workload>}"

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"

remote="$(scripts/remote-for.sh "$env" "$name")"
export INCUS_REMOTE="$remote"

if ! incus exec "$name" -- true >/dev/null 2>&1; then
  echo "FAIL: cannot exec into $name (remote $remote)" >&2
  exit 1
fi

fail=0

# Run a remote check script in the guest (via stdin) and fail the local run
# on a nonzero exit or any "FAIL:" line.
check() {
  local script out rc
  script="$1"
  out="$(incus exec "$name" -- bash -s -- "$env" <<<"$script")" && rc=0 || rc=$?
  printf '%s\n' "$out" | sed 's/^/  /'
  if [ "$rc" -ne 0 ] || printf '%s\n' "$out" | grep -q '^FAIL:'; then
    return 1
  fi
}

# --- Remote check scripts (executed in the guest) -------------------------

mosquitto_checks() {
  cat <<'EOS'
set -u
fail=0
pkg="$(systemctl cat mosquitto.service | sed -n 's|.*\(/nix/store/[^ ]*-mosquitto[^/ ]*\)/sbin/mosquitto.*|\1|p' | head -1)"
pub="$pkg/bin/mosquitto_pub"
sub="$pkg/bin/mosquitto_sub"
if [ ! -x "$pub" ]; then
  echo "FAIL: mosquitto clients not found at $pkg"
  exit 1
fi
# Passwords come from the sops-rendered files (root-readable); using them
# here proves the secret wiring end to end.
z2m="$(cat /run/secrets/mqtt_z2m)"
hass="$(cat /run/secrets/mqtt_hass)"
exporter="$(cat /run/secrets/mqtt_exporter)"

# Allow path: the z2m account can publish and the hass account can read it
# back (both per-user credentials from sops).
if "$pub" -h 127.0.0.1 -u z2m -P "$z2m" -t interaction/allow -m ping -q 1 >/dev/null &&
  "$sub" -h 127.0.0.1 -u hass -P "$hass" -t interaction/allow -C 1 -W 5 >/dev/null; then
  echo "ok: z2m publish + hass subscribe (credentials resolve)"
else
  echo "FAIL: authenticated publish/subscribe failed"
  fail=1
fi

# Deny path: mosquitto_pub always exits 0 (even for a v5 denial), but with
# MQTT v5 a denied publish emits "Warning: Publish N failed: Not
# authorized." - assert on that text. The allow path above does not need
# this: the retained message is actually delivered and read back.
denied="$("$pub" -V 5 -h 127.0.0.1 -u exporter -P "$exporter" -t interaction/allow -m nope -q 1 2>&1 || true)"
if grep -q "Not authorized" <<<"$denied"; then
  echo "ok: exporter denied on interaction/#"
else
  echo "FAIL: exporter was allowed to publish to interaction/#"
  fail=1
fi

# Persistence: a retained message survives a broker restart. Dev-only -
# restarting the homelab broker would drop the smart-home clients.
if [ "$1" = dev ]; then
  "$pub" -h 127.0.0.1 -u z2m -P "$z2m" -t interaction/persist -m survive -r -q 1 >/dev/null
  systemctl restart mosquitto.service
  for _ in $(seq 1 30); do
    systemctl is-active --quiet mosquitto.service && break
    sleep 1
  done
  got="$("$sub" -h 127.0.0.1 -u hass -P "$hass" -t interaction/persist -C 1 -W 15 2>/dev/null || true)"
  if [ "$got" = "survive" ]; then
    echo "ok: retained message survived a broker restart"
  else
    echo "FAIL: retained message lost across broker restart"
    fail=1
  fi
  "$pub" -h 127.0.0.1 -u z2m -P "$z2m" -t interaction/persist -n -r -q 1 >/dev/null
fi
exit "$fail"
EOS
}

home_assistant_checks() {
  cat <<'EOS'
set -u
fail=0
# The recorder's co-located Postgres: unit active and the hass DB answers.
if systemctl is-active --quiet postgresql.service; then
  echo "ok: postgresql.service active"
else
  echo "FAIL: postgresql.service is not active"
  fail=1
fi
pgpkg="$(systemctl cat postgresql.service | sed -n 's|.*\(/nix/store/[^ ]*-postgresql[^/ ]*\)/bin.*|\1|p' | head -1)"
if [ -n "$pgpkg" ] &&
  runuser -u postgres -- "$pgpkg/bin/psql" -d hass -tAc "SELECT 1" >/dev/null 2>&1; then
  echo "ok: recorder database 'hass' answers"
else
  echo "FAIL: recorder database 'hass' not reachable"
  fail=1
fi
# The frontend must answer on loopback (fast TCP probe - the guest may not
# carry curl under modules/minimal.nix).
if timeout 5 bash -c '</dev/tcp/127.0.0.1/8123' 2>/dev/null; then
  echo "ok: home-assistant answers on 127.0.0.1:8123"
else
  echo "FAIL: home-assistant does not answer on 127.0.0.1:8123"
  fail=1
fi
# Custom components: packaged into the HA derivation (not /var/lib/hass), so
# presence proves the customComponents wiring (bead 3qz adjacent).
hapkg="$(systemctl cat home-assistant.service | sed -n 's|.*\(/nix/store/[^ ]*-home-assistant[^/ ]*\)/bin/hass.*|\1|p' | head -1)"
ccd="$(find "$hapkg" -maxdepth 5 -type d -name custom_components 2>/dev/null | head -1)"
if [ -n "$ccd" ] && [ -d "$ccd/audiconnect" ] && [ -d "$ccd/easee" ]; then
  echo "ok: custom components present in the HA package"
else
  echo "FAIL: custom components (audiconnect/easee) not found in $ccd"
  fail=1
fi
exit "$fail"
EOS
}

backup_checks() {
  cat <<'EOS'
set -u
fail=0
if systemctl is-enabled --quiet restic-backups-system.timer &&
  systemctl list-timers restic-backups-system.timer --no-legend | grep -q .; then
  echo "ok: restic backup timer enabled and scheduled"
else
  echo "FAIL: restic-backups-system.timer not enabled/scheduled"
  fail=1
fi
if systemctl is-active --quiet restic-exporter.service; then
  echo "ok: restic-exporter active"
else
  echo "FAIL: restic-exporter.service is not active"
  fail=1
fi
exit "$fail"
EOS
}

case "$name" in
  mosquitto) check "$(mosquitto_checks)" || fail=1 ;;
  home-assistant) check "$(home_assistant_checks)" || fail=1 ;;
  backup)
    # The deep assertion (restic check + restore for every backed-up guest)
    # is the gated `interaction-restore-test` compose step
    # (RUN_RESTORE_TEST=1); this stays the cheap always-on half.
    check "$(backup_checks)" || fail=1
    ;;
  *)
    echo "interaction: no checks for '$name' (skipped)"
    exit 0
    ;;
esac

if [ "$fail" -ne 0 ]; then
  echo "interaction $name: FAILED" >&2
  exit 1
fi
echo "interaction $name: OK"
