# Layer-2 workload interaction tests (bead nix-workloads-udk): one NixOS VM
# host runs the guest modules as a declarative systemd-nspawn container
# (NixOS `containers.*`), so the tests need no incus, no Colima and no
# remotes - only a builder. One test per critical service keeps failures
# attributable; the dev `process-compose` flow can orchestrate the
# derivations, but the tests themselves never touch a deployed guest.
#
# Secrets: the VM/container cannot decrypt the repo's sops files (they are
# bound to guest keys), so each test provisions synthetic secrets: the host
# generates an age keypair, encrypts `plainSecrets` (a YAML fixture) at test
# setup, and the files are bind-mounted into the container. With
# `local.env = "dev"` (the tested module set is built for `dev`),
# modules/sops-env.nix already points `sops.age.keyFile` at
# /etc/nix-workloads/dev-age.key - the fixture mounts its key exactly there,
# so no keyFile override is needed. This proves the sops -> secret-file ->
# service wiring end to end, not the production key material (that is the
# live smoke tier).
#
# Usage (see the `container-test-*` packages in flake.nix):
#   import ./lib/container-test.nix {
#     inherit lib pkgs;
#     name = "container-test-mosquitto";
#     containerName = "mosquitto";
#     containerConfig = { imports = [ <guest module set> <overrides> ]; };
#     plainSecrets = "mqtt_z2m: ...";
#     testScript = ''...assertions via `cont "cmd"`...'';
#   }
{
  lib,
  pkgs,
  name,
  containerName,
  containerConfig,
  specialArgs ? { },
  plainSecrets,
  testScript,
  hostMemory ? 2048,
}:
pkgs.testers.nixosTest {
  inherit name;
  nodes.host =
    args@{ ... }:
    {
      imports = [
        {
          # Fixture tooling config could live here if shared; the per-test
          # overrides live in `containerConfig`.
        }
      ];
      # Fixture tooling on the VM host: age makes the keypair, sops encrypts.
      environment.systemPackages = [
        pkgs.age
        pkgs.sops
      ];
      virtualisation.memorySize = hostMemory;
      containers.${containerName} = {
        # The guest modules resolve `env`/`name` from module args
        # (modules/local.nix); the containers module merges this into the
        # container's own `specialArgs` - the host's `_module.args` do NOT
        # propagate into the container eval.
        specialArgs = specialArgs;
        # Started from the test script AFTER the fixture exists (sops-nix
        # decrypts during container activation).
        autoStart = false;
        bindMounts = {
          # The fixture's age key, at the exact path modules/sops-env.nix
          # forces for non-homelab envs.
          key = {
            hostPath = "/etc/sops-age-test/key.age";
            mountPoint = "/etc/nix-workloads/dev-age.key";
          };
          # The fixture's encrypted secrets.
          secrets = {
            hostPath = "/etc/sops-age-test/secrets.yaml";
            mountPoint = "/etc/sops-test-secrets.yaml";
          };
        };
        config = containerConfig;
      };
    };
  testScript = ''
    import shlex

    host.start()

    # --- synthetic secrets fixture --------------------------------------
    host.succeed("mkdir -p /etc/sops-age-test")
    host.succeed("age-keygen -o /etc/sops-age-test/key.age 2>/dev/null")
    host.succeed("chmod 600 /etc/sops-age-test/key.age")
    pub = host.succeed("age-keygen -y /etc/sops-age-test/key.age").strip()
    host.succeed(
        "printf %s > /tmp/plain-secrets.yaml " + shlex.quote(${builtins.toJSON plainSecrets})
    )
    host.succeed(f"sops --age {pub} -e /tmp/plain-secrets.yaml > /etc/sops-age-test/secrets.yaml")
    host.succeed("chmod 600 /etc/sops-age-test/secrets.yaml")

    # --- start the container under test ---------------------------------
    host.succeed("nixos-container start ${containerName}")

    def cont(cmd):
        """Run a command inside the container and return its output."""
        return host.succeed(mcmd(cmd))

    def mcmd(cmd):
        """The raw exec-in-container command line (for
        wait_until_succeeds/fail - which take a command STRING, not a
        pre-executed result). `nixos-container run` execs via nsenter with no
        TTY attach (`machinectl shell` allocates a session terminal and can
        hang). The script re-quotes each argument itself, so pass sh/-c/cmd
        as three separate argv elements."""
        return f"nixos-container run ${containerName} -- sh -c {shlex.quote(cmd)}"

    ${testScript}
  '';
}
