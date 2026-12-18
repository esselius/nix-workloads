{ lib, config, ... }:
let
  # Internal ACME certificate authority. Pinned on the vpn bridge; clients reach
  # it by name (`step-ca.int.esselius.dev`, an A record in the network zone) and
  # trust the Esselius Root CA, so the issued certs are already trusted.
  inv = import ../../inventory.nix;
  staticIp = inv.ipFor config.local.env "step-ca";
in
{
  resource.incus_instance.step-ca = {
    name = "step-ca";
    image = "images:nixos/26.05";
    profiles = [
      "default"
      "container"
      "vpn"
    ];
    running = true;

    # step-ca is the one stateful guest without a custom volume: its badger DB
    # lives on the rootfs (/var/lib/step-ca). Snapshot the instance itself so
    # `task snap`/`task restore-snap` cover it; the restic job remains the
    # off-host backup.
    # Resource limits come from inventory.nix `memory` (swap cap + OOM order
    # only; the hard limit inherits the shared `container` profile).
    config = inv.memoryConfig "step-ca" // config.local.snapshotPolicies.daily;

    # Instance-level eth0 override. incus validates the instance device on its
    # own (it does not inherit the profile's `network`), so the full NIC has to
    # be restated here, pinned to the same bridge as the `vpn` profile.
    device = [
      {
        name = "eth0";
        type = "nic";
        properties = {
          "network" = config.local.vpnBridge;
          "ipv4.address" = staticIp;
        };
      }
    ];

    # Seed root's SSH key on create (see terraform/example/default.nix for why
    # `incus file push` needs the uid/gid/mode flags). Runs only on create.
    provisioner = [
      {
        "local-exec".command = ''
          incus file push --uid 0 --gid 0 --mode 600 "$HOME/.ssh/id_ed25519.pub" "${config.local.incus.defaultRemote}:''${self.name}/root/.ssh/authorized_keys" --create-dirs
        '';
      }
    ];
  };
}
