# Zigbee coordinator recovery (dead dongle)

The house runs one Zigbee coordinator: a **SONOFF ZBDongle-E** (EmberZNet/EFR32)
on `rpi5-8gb`, passed into the `zigbee2mqtt` guest as a `unix-char` device
(`source=/dev/serial/by-id/…`, presented in-guest as `/dev/ttyACM0`). The
instance is pinned to that board — the dongle is physical and never migrates
(see README "Known risks"). If the dongle dies, lights, heating and every
Zigbee sensor drop off the network. This runbook recovers the network on a
spare coordinator **without re-pairing devices** (path A), and documents the
worst case where that is impossible (path C).

Status: written from repo facts and the Zigbee2MQTT upstream docs
(backup/restore FAQ, IEEE-address guide); not yet rehearsed on real hardware.
Tracked as `nix-workloads-629`; RF/coordinator hygiene is `nix-workloads-xkz`.

## What the backups do and do not contain

Zigbee2MQTT state lives on the `zigbee2mqtt-data` incus custom volume, mounted
at `/var/lib/zigbee2mqtt`:

| File | Contents | Recovery relevance |
| --- | --- | --- |
| `database.db` | Device, endpoint and group records — every device's IEEE address, friendly name, definition. First line holds the **coordinator's own IEEE address** (`type":"Coordinator","ieeeAddr":…`). | The device inventory. Without it, HA loses its entity mapping even if the radio network is restored. |
| `state.json` | Last-known-state cache. | Nice to have; not authoritative. |
| `configuration.yaml` | The NixOS-module-rendered settings. The network key is a `!`-reference to the sops-rendered template, so **no plaintext key on disk here**. `pan_id`, `ext_pan_id` and `channel = 11` are pinned in git (`guests/zigbee2mqtt/default.nix`). | Confirms the network parameters, which must match the restored network. |
| `coordinator_backup.json` | The **radio network backup**, rewritten automatically on every z2m startup: network key, PAN ID, extended PAN ID, channel, and (driver-dependent) device link keys. | The thing that makes a no-re-pair migration possible. **Contains the network key — treat as a secret.** Never commit it; it only lives in the volume, the restic repo (encrypted) and incus snapshots. |

Not covered by anything in this volume: the live mesh **routing table** (the
mesh rebuilds itself), the coordinator hardware itself, and the Home Assistant
side (entity registry, automations — that is HA's own restic scope).

Backup layers for this volume:

- **restic** (`local.backup.paths = [ "/var/lib/zigbee2mqtt" ]`), stored on the
  `backup` workload; verified by `task restore-test -- zigbee2mqtt`.
- **daily incus volume snapshots** (`local.snapshotPolicies.daily`) plus a
  `pre-deploy-*` snapshot on every `task deploy`; list with
  `task snapshots -- zigbee2mqtt`.

Zigbee2MQTT also has a UI "download backup" (Settings → Tools) which produces a
zip of the data folder — a convenient manual escape hatch, but it excludes
`log/` and `ota/` and is not part of the automated chain.

## Identify the coordinator (is it actually dead?)

The pinned by-id path is in `terraform/zigbee2mqtt/default.nix`:

```fish
# current: on rpi5-8gb
ls -l /dev/serial/by-id/          # expect …ITEAD_SONOFF_Zigbee_3.0_USB_Dongle_Plus_V2_20230807100441-if00
```

Symptoms and checks, on `rpi5-8gb`:

- In-guest, the unit does not crash-loop when the dongle disappears:
  `ConditionPathExists = /dev/ttyACM0` skips it instead
  (`systemctl show -p ConditionResult zigbee2mqtt` → `no`). That is a sign the
  device is missing, not necessarily dead.
- Host-side: `dmesg | grep -i 'ttyACM\|cdc_acm'` — no enumeration after a
  re-plug, or a persistent `-18`/reset storm, points at dead hardware.
- `z2m` logs (`journalctl -u zigbee2mqtt -f`) show serial timeouts / "port
  unavailable".

## Path A — replace with the same model (identity preserved, no re-pairing)

The ZBDongle-E is EmberZNet, and `serial.adapter = "ember"` is one of the two
drivers (with zstack) with full coordinator backup/restore support. An
ember → ember replacement keeps the whole network.

**Why the IEEE copy matters:** paired devices address the coordinator by its
IEEE address. The backup restores the *network* (key, PAN/EPID, channel), but
the ember driver does not write the *manufacturing* IEEE address of the new
stick — that must be copied manually, or some devices will fail to talk to the
new coordinator.

1. **Record the old identity first** (while it is still recoverable):
   coordinator IEEE from the z2m frontend (Settings → About → "Coordinator IEEE
   Address") or the first line of `database.db`; keep a copy of
   `coordinator_backup.json`. If the dongle is already dead, read the IEEE from
   the backup copies (volume snapshot / restic).
2. **Prepare the spare off-box** (plug it into a laptop, not the Pi):
   flash the coordinator (NCP) firmware per the z2m EmberZNet adapter page if
   the spare is not already flashed; then write the old IEEE address onto it
   with **XZG Multi-Tool** (supports EFR32; on firmware without NV3-token
   support the `MFG_CUSTOM_EUI_64` fallback is a **one-time write** — if that
   is your only option, this pre-provisioning write is the right one to spend
   it on).
3. **Swap hardware** on `rpi5-8gb`: stop nothing first — the z2m unit is
   already skipped without `/dev/ttyACM0` — unplug the dead dongle, plug in the
   spare. Leave the `zigbee2mqtt-data` volume untouched.
4. **Point the instance at the new by-id path.** A new stick has a different
   serial number, so edit `source` in `terraform/zigbee2mqtt/default.nix`
   (keep the `unix-char` type and the `/dev/ttyACM0` in-guest `path`; the
   `unix-hotplug` alternative was rejected because a reboot left
   `/dev/ttyACM0` missing), then:

   ```fish
   ENV=homelab task plan -- zigbee2mqtt   # confirm only the device source changes
   ENV=homelab task up -- zigbee2mqtt
   ```

   This is an instance-device change only — no NixOS rebuild, no `task deploy`.
5. **Start z2m and watch the restore.** Start the unit (restart the guest or
   `incus exec zigbee2mqtt -- systemctl start zigbee2mqtt`). On startup z2m
   compares the coordinator's network state against `coordinator_backup.json`
   and restores the backup when they differ — the journal should show the
   restore, not a fresh network formation. If the logs say it formed a **new**
   network, stop immediately (`systemctl stop zigbee2mqtt`) and investigate
   before any device could join it.
6. **Verify.**
   - `ENV=homelab task verify -- zigbee2mqtt` (systemd + bridge unit active).
   - `zigbee2mqtt/bridge/state` = `online`; the device list matches
     `database.db`.
   - Flip a light / check a sensor in HA. Router devices rejoin within
     minutes; battery devices wake on their next event (press a button to
     force it); mesh routing and LQI numbers settle over up to ~24 h.
7. **Refresh the backups**: the new stick rewrites `coordinator_backup.json`
   on startup; confirm the mtime, and let the next restic run pick it up.

**Rollback:** the data volume is never touched in path A, so a failed restore
leaves the pre-existing state intact (plus the pre-`up` incus snapshot). If
the spare will not take the network, fall back to path C with the volume
preserved.

## Path B — the volume is lost too

If `zigbee2mqtt-data` was destroyed along with the dongle (host pool failure),
restore the data dir **first**, then do path A from step 2:

- Preferred: the latest incus snapshot —
  `task restore-snap -- zigbee2mqtt [snapshot] --force` (destructive, stops
  the guest; see README "Rollback snapshots (incus)").
- Otherwise the last restic snapshot from the in-guest repo (README
  "Backups (restic)"); `task restore-test -- zigbee2mqtt` proves it restores.

Check `coordinator_backup.json`, `database.db` and `configuration.yaml` all
came back before starting z2m — a half-restored data dir can make z2m form a
new network.

## Path C — worst case: identity cannot be preserved (re-pair everything)

Needed when the spare cannot take the old IEEE (one-time-write fallback
already spent elsewhere, or the only spare is a different chip family), or the
coordinator backup was never written / is corrupt.

What re-pairing costs: every device must re-join and gets **new device
records** — friendly names can be reused, but IEEE-based identities change, so
HA's entities break (old entities go unavailable, automations/dashboards need
re-linking) and groups/bindings must be re-created. Recorder history survives
per entity only where the entity ID is reused.

Outline (do not start this casually — path A is minutes of radio work versus
an evening of walking the house):

1. With the fresh stick and the existing (empty-of-network) config, let z2m
   form a new network; confirm `pan_id`/`ext_pan_id`/`channel` from git.
2. Permit join and re-pair room by room; wake battery devices by button.
3. Recreate groups, bindings and any per-device overrides (remember to redo
   the availability/`last_seen` expectations that are in the module config).
4. Re-link HA entities and automations, then re-verify every safety-relevant
   automation (heating, lights) before trusting the house again.

## Spares and expected recovery time

- **Keep one spare ZBDongle-E** flashed with current coordinator firmware.
  Same chip family = the official ember → ember no-re-pair path. When it
  arrives, flash it and (per step 2 above) write the *then-current* coordinator
  IEEE onto it once — after that it is plug-and-go even if the live dongle
  dies irrecoverably later. Note the IEEE write can be one-time on some
  firmware; after a real replacement (or an IEEE change), refresh the spare
  again.
- **Path A**: ~30–60 min hands-on (IEEE copy, terraform apply, z2m restart)
  plus hours of background mesh re-pathing; battery devices only rejoin on
  their next wake-up.
- **Path B**: add the restore of the volume (minutes, from snapshots/restic).
- **Path C**: a full re-pairing session; plan it as a maintenance window.

## Standing hygiene

- After every coordinator change, confirm
  `incus exec zigbee2mqtt -- ls -l /var/lib/zigbee2mqtt/coordinator_backup.json`
  shows a fresh mtime, and that `task snapshots -- zigbee2mqtt` and
  `task restore-test -- zigbee2mqtt` stay green.
- Any change to the dongle (replacement, host change) is a
  `terraform/zigbee2mqtt/default.nix` change first, `task plan` before `task
  up`, so the reviewable diff always shows the by-id path move.
