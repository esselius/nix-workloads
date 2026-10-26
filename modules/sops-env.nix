{
  config,
  lib,
  ...
}:
{
  # In `dev`, guests decrypt the synthetic dev secrets with a dev-only age key
  # (pushed to /etc/nix-workloads/dev-age.key by `task deploy`) instead of their
  # own per-guest host key. The key can decrypt only `secrets/dev/`; production
  # secrets stay encrypted to the homelab guests. The homelab keeps per-guest
  # host keys.
  config = lib.mkIf (config.local.env != "homelab") {
    sops.age.keyFile = lib.mkForce "/etc/nix-workloads/dev-age.key";
    sops.age.sshKeyPaths = lib.mkForce [ ];
  };
}
