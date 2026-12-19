{
  description = "Smart-home workloads as incus instances on rpi5-8gb (nix-homelab-hosts)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

    flake-parts.url = "github:hercules-ci/flake-parts";

    terranix = {
      url = "github:terranix/terranix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Used to build the pysignalr Home Assistant dependency from its
    # pyproject.toml (see pkgs/pysignalr.nix).
    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Home Assistant band-aid: `adama` ran HA from nixpkgs-unstable (2026.9.x),
    # but this repo pins nixos-26.05 (HA 2026.5.x). Copying a newer `.storage` /
    # config onto an older HA is a downgrade, so the `home-assistant` workload
    # overlays only HA (and its Python closure) from this pinned unstable
    # revision, leaving everything else on the 26.05 pin. Drop this input and
    # the overlay once NixOS 26.11 ships HA 2026.9+. See README.
    nixpkgs-ha = {
      url = "github:NixOS/nixpkgs/55ba7f49ef2962b42cbd126522b7df5f95037679";
    };

    # The devShell (agents' tooling: `bd`, sops, opentofu, ...) tracks
    # nixpkgs-unstable so the tracker binaries stay current — `bd` 1.0.x in the
    # 26.05 pin cannot read the newer embeddeddolt schema (bd migrate/1.3.x).
    # This touches only interactive tooling: guests and terranix configs keep
    # building from the `nixpkgs` (26.05) pin.
    nixpkgs-unstable = {
      url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    };
  };

  outputs =
    inputs@{
      self,
      flake-parts,
      nixpkgs,
      nixpkgs-ha,
      nixpkgs-unstable,
      terranix,
      sops-nix,
      ...
    }:
    let
      lib = nixpkgs.lib;

      # The HA package (with its own Python closure, e.g. python314Packages)
      # from the pinned unstable revision. Overlaying the single attribute -
      # rather than setting `services.home-assistant.package` - keeps the
      # module's `buildHomeAssistantComponent` and our custom components on the
      # same HA/python, since they resolve `home-assistant` from `pkgs`.
      haPkgs = nixpkgs-ha.legacyPackages.aarch64-linux;
      homeAssistantOverlay = _final: _prev: {
        home-assistant = haPkgs.home-assistant;
      };
      homeAssistantOverlayModule = {
        nixpkgs.overlays = [ homeAssistantOverlay ];
      };

      # Single source of truth: every workload is a sibling directory under
      # guests/ (mirrored by terraform/<name>/). Adding a workload means
      # creating those two directories - there is no list to keep in sync here,
      # in the terranix configs, in nixosConfigurations, or in the checks.
      workloads = builtins.attrNames (
        lib.filterAttrs (_: type: type == "directory") (builtins.readDir ./guests)
      );

      # The only per-guest deviations from the common shape. Anything not listed
      # imports sops-nix and takes no extra specialArgs.
      guestMeta = {
        example = {
          sops = false;
        };
        # Dev-only TLS SNI ingress; no secrets.
        edge = {
          sops = false;
        };
        home-assistant = {
          sops = true;
          specialArgs = {
            pyproject-nix-lib = inputs.pyproject-nix.lib;
          };
          extraModules = [ homeAssistantOverlayModule ];
        };
      };
      metaFor = name: guestMeta.${name} or { sops = true; };

      # `-dev` variants are the same guest systems built for the local testbed
      # env (see inventory.nix); they share every module and differ only in the
      # `env` specialArg, so components can be trialled locally before a
      # homelab rollout.
      devAttrs = map (name: "${name}-dev") workloads;
      allAttrs = workloads ++ devAttrs;

      # The DNS zone is shared infrastructure, not a guest workload. It still
      # uses the same terranix/tf wrapper, but has no nixosConfiguration.
      infraWorkloads = [ "dns" ];
      infraAttrs = infraWorkloads ++ map (name: "${name}-dev") infraWorkloads;
      tfWorkloads = workloads ++ infraWorkloads;
      checkAttrs = allAttrs ++ infraAttrs;

      # Environments for the `tf` wrapper / Taskfile: each maps to the guest
      # system's attr suffix and its terranix state dir. The incus remote is
      # deliberately not baked here: it comes from inventory placement in the
      # terranix config and from each resource's explicit `remote`.
      inv = import ./inventory.nix;
      contract = import ./lib/contract.nix { inherit lib inv; };
      defaultEnv = "homelab";
      envCases = lib.concatStringsSep "\n" (
        lib.mapAttrsToList (
          envName: _cfg:
          let
            suffix = if envName == defaultEnv then "" else "-${envName}";
            dir = if envName == defaultEnv then "terraform" else "terraform/${envName}";
          in
          ''
            ${envName})
              attr="$name${suffix}"; workdir="${dir}/$name"
              ;;
          ''
        ) inv.envs
      );

      # One workload's system for a env. The module list is shared with the
      # NixOS test generator so a guest test boots the same OS contract.
      mkGuest =
        env: name:
        {
          test ? false,
        }:
        let
          meta = metaFor name;
        in
        {
          specialArgs = (meta.specialArgs or { }) // {
            inherit env name;
          };
          modules =
            # kanidm 1.11 is EOL-insecure upstream but the `kanidm` workload
            # still runs it; allowing it here keeps `nix flake check` green
            # until the guest is upgraded to 1.12 (needs `kanidmd domain
            # upgrade-check` + data migration - see beads nix-workloads-8ja).
            # Skipped for the VM-test skeleton: it injects `pkgs` externally,
            # and the nixpkgs module rejects `nixpkgs.config` in that case.
            lib.optionals (!test) [
              {
                nixpkgs.config.permittedInsecurePackages = [
                  "kanidm-with-secret-provisioning-1.11.2"
                ];
              }
            ]
            ++ lib.optionals (meta.sops or true) [
              sops-nix.nixosModules.sops
              # Restic client (shared); only acts on guests that set
              # `local.backup.paths`, and needs sops for the repo credentials.
              ./modules/backup.nix
              # `dev` guests decrypt with the dev-only age key (pushed at
              # deploy), so no secret re-keying/overlay is needed.
              ./modules/sops-env.nix
            ]
            ++ meta.extraModules or [ ]
            ++ [
              ./modules/local.nix
              ./modules/lxc-credentials.nix
              # Container-specific size cuts (no self-build/install tooling,
              # docs, or nixpkgs-source flake pin); see modules/minimal.nix.
              # The VM test omits it: installer-only options do not exist in a
              # test node.
              (lib.optionalAttrs (!test) { imports = [ ./modules/minimal.nix ]; })
              ./modules/monitoring-agent.nix
              ./modules/nix-cache.nix
              # Reload nginx when an ACME cert lands after nginx started.
              ./modules/nginx-acme-reload.nix
              ./guests/${name}
            ];
        };
      mkSystem =
        env: name:
        let
          guest = mkGuest env name { };
        in
        nixpkgs.lib.nixosSystem {
          system = "aarch64-linux";
          inherit (guest) specialArgs modules;
        };
    in
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [ terranix.flakeModule ];

      systems = [
        "aarch64-darwin"
        "aarch64-linux"
      ];

      flake.lib = contract;

      # Homelab systems keep their bare names; the local testbed variants are
      # suffixed `-dev`.
      flake.nixosConfigurations =
        lib.genAttrs workloads (mkSystem "homelab")
        // lib.listToAttrs (map (name: lib.nameValuePair "${name}-dev" (mkSystem "dev" name)) workloads);

      perSystem =
        {
          config,
          pkgs,
          lib,
          ...
        }:
        let
          # Tooling set for the devShell; see the nixpkgs-unstable input note.
          unstablePkgs = inputs.nixpkgs-unstable.legacyPackages.${pkgs.system};

          tf = pkgs.writeShellApplication {
            name = "tf";
            runtimeInputs = [
              pkgs.terranix
              pkgs.opentofu
              # Used by the instance `local-exec` provisioner to seed the
              # guest's root SSH key on create.
              pkgs.incus-lts.client
              # `tf` evaluates the flake to build the terranix JSON.
              pkgs.nix
            ];
            text = ''
              if [ $# -lt 2 ]; then
                echo "Usage: [ENV=<env>] tf <name> <init|plan|apply|destroy> [tofu args...]"
                echo "Workloads: ${lib.concatStringsSep " " tfWorkloads}"
                echo "Envs: ${lib.concatStringsSep " " (lib.attrNames inv.envs)}"
                exit 1
              fi
              name="$1"
              action="$2"
              shift 2

              case "$action" in
                init|plan|apply|destroy) ;;
                *) echo "Unknown action: $action (init|plan|apply|destroy)"; exit 1 ;;
              esac

              # Which environment to target. `dev` suffixes the guest attr and
              # keeps its terranix state under terraform/<env>/.
              env="''${ENV:-${defaultEnv}}"
              attr=""
              workdir=""
              case "$env" in
              ${envCases}
                *) echo "Unknown ENV: $env" >&2; exit 1 ;;
              esac

              json="$(nix build ".#$attr.config" --no-link --print-out-paths)"
              mkdir -p "$workdir"
              ln -sf "$json" "$workdir/config.tf.json"
              cd "$workdir"
              case "$action" in
                init) tofu init "$@" ;;
                *) tofu init && tofu "$action" "$@" ;;
              esac
            '';
          };

          # One check per workload, so the inner loop can evaluate a single
          # workload (`task check -- <name>`) instead of every workload. Each
          # forces the workload's toplevel (guests only) and its terranix config
          # (eval, not build): it fails if either stops evaluating. DNS is
          # terranix-only, so it has no toplevel to force.
          evalChecks = lib.genAttrs checkAttrs (
            name:
            let
              guest = builtins.elem name allAttrs;
            in
            builtins.deepSeq
              (
                lib.optionals guest [
                  self.nixosConfigurations.${name}.config.system.build.toplevel.drvPath
                ]
                ++ [
                  config.terranix.terranixConfigurations.${name}.result.terraformConfiguration.drvPath
                ]
              )
              (
                pkgs.runCommand "eval-${name}" { } ''
                  touch $out
                ''
              )
          );
        in
        {
          terranix.terranixConfigurations =
            lib.genAttrs workloads (name: {
              terraformWrapper.package = pkgs.opentofu.withPlugins (_: [ ]);
              modules = [
                ./terraform/common.nix
                ./terraform/envs/homelab.nix
                {
                  local.workload = name;
                }
                ./terraform/${name}
              ];
            })
            // lib.listToAttrs (
              map (
                name:
                lib.nameValuePair "${name}-dev" {
                  terraformWrapper.package = pkgs.opentofu.withPlugins (_: [ ]);
                  modules = [
                    ./terraform/common.nix
                    ./terraform/envs/dev.nix
                    {
                      local.workload = name;
                    }
                    ./terraform/${name}
                  ];
                }
              ) workloads
            )
            // {
              dns = {
                terraformWrapper.package = pkgs.opentofu.withPlugins (_: [ ]);
                modules = [
                  ./terraform/common.nix
                  ./terraform/envs/homelab.nix
                  ./terraform/dns
                ];
              };
              dns-dev = {
                terraformWrapper.package = pkgs.opentofu.withPlugins (_: [ ]);
                modules = [
                  ./terraform/common.nix
                  ./terraform/envs/dev.nix
                  ./terraform/dns
                ];
              };
            };

          # Interactive tooling comes from nixpkgs-unstable (see the input
          # comment); `tf` stays on the pinned set since it is a flake package.
          devShells.default = unstablePkgs.mkShell {
            packages = [
              unstablePkgs.opentofu
              unstablePkgs.terranix
              # Drive the incus remotes from the Mac for bootstrap/debugging.
              unstablePkgs.incus-lts.client
              # `task dev-access-*`: parse `colima status --json` and verify
              # dev name resolution.
              unstablePkgs.jq
              unstablePkgs.bind
              # Render/run the generated dev process graph.
              unstablePkgs.process-compose
              unstablePkgs.nixfmt
              # Edit secrets and derive age recipients from SSH keys.
              unstablePkgs.sops
              unstablePkgs.age
              unstablePkgs.ssh-to-age
              # Persistent, dependency-aware task memory for agents (`bd`).
              # See AGENTS.md "Issue tracking (beads)".
              unstablePkgs.beads
              # `task dr-restore`: restic copy a homelab repo into the dev env.
              unstablePkgs.restic
              # Administer the kanidm (idm) workload; Kanidm is CLI-first.
              # 1.12 client (targeting the guest's 1.11 server): kanidm_1_11
              # is marked EOL-insecure in BOTH 26.05 and unstable, which
              # refuses to build the whole shell. Unstable only offers
              # kanidm_1_12, and its client stays compatible for admin use.
              unstablePkgs.kanidm_1_12
              # Push closures to the Attic cache workload and the external
              # Cachix fallback (`task cache-push`).
              unstablePkgs.attic-client
              unstablePkgs.cachix
              tf
            ];
            # sops does not read ~/.ssh/id_ed25519 directly; derive a native age
            # identity from it on the fly (matches nix-homelab-hosts).
            shellHook = ''
              export SOPS_AGE_KEY_CMD="ssh-to-age -private-key -i $HOME/.ssh/id_ed25519"
            '';
          };

          formatter = pkgs.writeShellApplication {
            name = "fmt-nix-workloads";
            runtimeInputs = [
              pkgs.fd
              pkgs.nixfmt
            ];
            text = ''
              if [ "$#" -eq 0 ]; then
                fd --extension nix --exec nixfmt {}
              elif [ "$1" = "--check" ]; then
                fd --extension nix --exec nixfmt --check {}
              else
                nixfmt "$@"
              fi
            '';
          };

          packages = {
            manifest-homelab = pkgs.writeText "manifest-homelab.json" (
              builtins.toJSON (contract.manifest "homelab")
            );
            manifest-dev = pkgs.writeText "manifest-dev.json" (builtins.toJSON (contract.manifest "dev"));
            process-compose-dev = pkgs.writeText "process-compose-dev.json" (
              builtins.toJSON (contract.processCompose "dev")
            );
          }
          // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
            # Smallest end-to-end guest test: the skeleton has no secrets or
            # external services, so it proves the shared guest shape still
            # boots and runs sshd. Needs a KVM-capable aarch64-linux builder
            # (the Mac linux-builder only has nixos-test, not kvm), so it is a
            # package rather than part of `nix flake check`.
            example-vm = pkgs.testers.nixosTest {
              name = "example-guest";
              nodes.machine =
                { modulesPath, ... }:
                {
                  disabledModules = [ "${modulesPath}/virtualisation/lxc-container.nix" ];
                  imports = [ ./guests/example ];
                  boot.isContainer = false;
                };
              testScript = ''
                machine.wait_for_unit("multi-user.target")
                machine.succeed("systemctl is-system-running")
                machine.succeed("systemctl is-active sshd.service")
              '';
            };

            # Same guest modules as the deployable system, booted as a VM.
            # This is the reusable generator; service-specific tests can pin
            # an expected unit without duplicating the module list.
            guest-test-example = import ./lib/guest-test.nix {
              inherit lib;
              pkgs = nixpkgs.legacyPackages.aarch64-linux;
              name = "example";
              modules = (mkGuest "dev" "example" { test = true; }).modules;
              specialArgs = builtins.removeAttrs (mkGuest "dev" "example" { test = true; }).specialArgs [
                "name"
              ];
            };

            # --- Layer-2 container tests (bead nix-workloads-udk) ----------
            # One NixOS VM host runs the guest modules as a systemd-nspawn
            # container (no incus/Colima/remotes; only a builder). Synthetic
            # sops secrets are generated at test setup and bind-mounted in,
            # so the tests prove the sops -> secret -> service wiring without
            # production key material. `dev` env + modules/sops-env.nix give
            # the container a keyFile at /etc/nix-workloads/dev-age.key, which
            # the fixture bind-mounts - no keyFile override needed.
            #
            # Shared overrides for every tested container: no central
            # monitoring (node_exporter/journal-upload/alloy would target an
            # absent monitoring guest), no networkd (nspawn gives the
            # container no eth0 to manage; assertions are loopback-only).
            container-test-mosquitto = import ./lib/container-test.nix {
              inherit lib;
              pkgs = nixpkgs.legacyPackages.aarch64-linux;
              name = "container-test-mosquitto";
              containerName = "mosquitto";
              specialArgs = (mkGuest "dev" "mosquitto" { }).specialArgs;
              plainSecrets = ''
                mqtt_z2m: test-z2m-password
                mqtt_hass: test-hass-password
                mqtt_nr: test-nr-password
                mqtt_p1ib: test-p1ib-password
                mqtt_exporter: test-exporter-password
              '';
              containerConfig =
                { lib, ... }:
                {
                  imports = (mkGuest "dev" "mosquitto" { }).modules;
                  local.monitoring.enable = lib.mkForce false;
                  # Decrypt the synthetic fixture instead of the repo's dev
                  # secrets (bound to the real dev age key).
                  sops.defaultSopsFile = lib.mkForce "/etc/sops-test-secrets.yaml";
                  sops.validateSopsFiles = lib.mkForce false;
                  systemd.network.enable = lib.mkForce false;

                  systemd.network.wait-online.enable = lib.mkForce false;
                  # Clients on PATH for the assertions (the fleet resolves
                  # them from the daemon's store path; the test does not
                  # have to).
                  environment.systemPackages = [
                    nixpkgs.legacyPackages.aarch64-linux.mosquitto
                  ];
                };
              testScript = ''
                host.wait_until_succeeds(
                    mcmd("systemctl is-active mosquitto"), timeout=180
                    )
                host.wait_until_succeeds(
                    mcmd("systemctl is-active mosquitto-exporter"), timeout=60
                    )

                # sops-nix decrypted the synthetic fixture into /run/secrets
                assert cont("cat /run/secrets/mqtt_z2m").strip() == "test-z2m-password"

                # Allow path: z2m publishes, hass reads the retained message back
                # (both per-user credentials from the fixture).
                cont(
                    "mosquitto_pub -h 127.0.0.1 -u z2m -P $(cat /run/secrets/mqtt_z2m) "
                    "-t interaction/allow -m ping -r -q 1"
                )
                got = cont(
                    "mosquitto_sub -h 127.0.0.1 -u hass -P $(cat /run/secrets/mqtt_hass) "
                    "-t interaction/allow -C 1 -W 15"
                ).strip()
                assert got == "ping", f"subscribe got {got!r}"

                # Deny path: the exporter account has rules for $SYS/# and
                # zigbee2mqtt/# only - publishing to interaction/# must be
                # refused by the broker's per-user ACL (machinectl propagates
                # the command's exit status).
                # Deny path: mosquitto_pub always exits 0, but with MQTT v5 a
                # denied publish emits "Warning: Publish N failed: Not
                # authorized." on stderr - assert on that text. The allow
                # path above is observable without any of this: the retained
                # message is actually delivered and read back.
                denied1 = cont(
                    "mosquitto_pub -V 5 -h 127.0.0.1 -u exporter "
                    "-P $(cat /run/secrets/mqtt_exporter) "
                    "-t interaction/allow -m nope -q 1 2>&1 || true"
                )
                denied2 = cont(
                    "mosquitto_pub -V 5 -h 127.0.0.1 -u exporter "
                    "-P $(cat /run/secrets/mqtt_exporter) "
                    "-t zigbee2mqtt/test -m nope -q 1 2>&1 || true"
                )
                print(denied1, denied2)
                assert "Not authorized" in denied1, f"exporter was allowed to publish to interaction/#: {denied1}"
                assert "Not authorized" in denied2, f"exporter was allowed to publish to zigbee2mqtt/#: {denied2}"

                # Persistence: a retained message survives a broker restart.
                cont(
                    "mosquitto_pub -h 127.0.0.1 -u z2m -P $(cat /run/secrets/mqtt_z2m) "
                    "-t interaction/persist -m survive -r -q 1"
                )
                cont("systemctl restart mosquitto.service")
                host.wait_until_succeeds(
                    mcmd("systemctl is-active mosquitto"), timeout=60
                    )
                got = cont(
                    "mosquitto_sub -h 127.0.0.1 -u hass -P $(cat /run/secrets/mqtt_hass) "
                    "-t interaction/persist -C 1 -W 15"
                ).strip()
                assert got == "survive", f"retained message lost (got {got!r})"
                cont(
                    "mosquitto_pub -h 127.0.0.1 -u z2m -P $(cat /run/secrets/mqtt_z2m) "
                    "-t interaction/persist -n -r -q 1"
                )
              '';
            };

            # The restic client module end to end: run the same
            # restic-backups-system unit the fleet uses against a scratch
            # local repo, then restore a file from the snapshot.
            container-test-backup = import ./lib/container-test.nix {
              inherit lib;
              pkgs = nixpkgs.legacyPackages.aarch64-linux;
              name = "container-test-backup";
              containerName = "backup";
              specialArgs = (mkGuest "dev" "backup" { }).specialArgs;
              plainSecrets = ''
                restic_password: test-repo-password
                restic_rest_password: test-rest-password
              '';
              containerConfig =
                { lib, ... }:
                {
                  imports = [
                    sops-nix.nixosModules.sops
                    ./modules/backup.nix
                    ./modules/sops-env.nix
                    ./modules/local.nix
                  ];
                  local.backup = {
                    paths = [ "/var/lib/data" ];
                    # Scratch repo in the container - no REST server needed.
                    repository = lib.mkForce "/var/lib/restic-repo";
                  };
                  system.stateVersion = "26.05";
                  systemd.network.enable = lib.mkForce false;

                  systemd.network.wait-online.enable = lib.mkForce false;
                  # The fixture sopsFile is bind-mounted at boot, not in the
                  # store - skip eval-time validation.
                  sops.validateSopsFiles = lib.mkForce false;
                  sops.secrets.restic_password.sopsFile = lib.mkForce "/etc/sops-test-secrets.yaml";
                  sops.secrets.restic_rest_password.sopsFile = lib.mkForce "/etc/sops-test-secrets.yaml";
                  environment.systemPackages = [
                    nixpkgs.legacyPackages.aarch64-linux.restic
                  ];
                };
              testScript = ''
                repo = "/var/lib/restic-repo/backup"
                pw = "/run/secrets/restic_password"

                # Under TCG each unit start takes seconds, so the container's
                # systemd takes minutes to settle. Poll the state, always
                # print diagnostics, and assert on the units under test - not
                # on a pristine "running" state.
                st = ""
                for i in range(30):
                    st = cont("systemctl is-system-running || true").strip()
                    print(f"poll {i}: container systemd is {st!r}")
                    if st in ("running", "degraded"):
                        break
                    host.sleep(15)
                print(cont("systemctl --failed --no-pager || true"))
                print(cont("journalctl -p err -n 30 --no-pager || true"))

                active = False
                for i in range(10):
                    s = cont("systemctl is-active restic-exporter || true").strip()
                    print(f"poll {i}: restic-exporter is {s}")
                    if s == "active":
                        active = True
                        break
                    host.sleep(15)
                assert active, "restic-exporter never became active"

                cont("mkdir -p /var/lib/data && echo important > /var/lib/data/precious.txt")
                # The same unit (and prune config) the fleet runs daily.
                cont("systemctl start restic-backups-system")
                # Restore from the snapshot and assert the file came back.
                cont(
                    f"rm -rf /tmp/restore && restic -r {repo} --password-file {pw} "
                    "restore latest --target /tmp"
                )
                got = cont("cat /tmp/var/lib/data/precious.txt").strip()
                assert got == "important", f"restore got {got!r}"
              '';
            };

            # Home Assistant: notify-typed unit reaching active means the
            # config parsed and setup completed; custom components must be
            # packaged. Heavy build (HA python env) - run it on a KVM-capable
            # runner, `nix flake check` only evaluates it.
            container-test-home-assistant = import ./lib/container-test.nix {
              inherit lib;
              pkgs = nixpkgs.legacyPackages.aarch64-linux;
              name = "container-test-home-assistant";
              containerName = "home-assistant";
              hostMemory = 4096;
              specialArgs = (mkGuest "dev" "home-assistant" { }).specialArgs;
              plainSecrets = "unused: fixture-not-needed";
              containerConfig =
                { lib, ... }:
                {
                  imports = (mkGuest "dev" "home-assistant" { }).modules;
                  sops.validateSopsFiles = lib.mkForce false;
                  # The restic client needs the backup server; not under test.
                  local.backup.paths = lib.mkForce [ ];
                  systemd.network.enable = lib.mkForce false;

                  systemd.network.wait-online.enable = lib.mkForce false;
                  security.acme.enable = lib.mkForce false;
                  services.nginx.enable = lib.mkForce false;
                };
              testScript = ''
                host.wait_until_succeeds(
                    mcmd("systemctl is-active home-assistant"), timeout=1800
                    )
                hapkg = cont(
                    "systemctl cat home-assistant.service "
                    "| sed -n 's|.*\\(/nix/store/[^ ]*-home-assistant[^/ ]*\\)/bin/hass.*|\\1|p' "
                    "| head -1"
                ).strip()
                assert hapkg, "could not resolve the HA package path"
                ccd = cont(
                    f"find {hapkg} -maxdepth 5 -type d -name custom_components | head -1"
                ).strip()
                assert ccd, "no custom_components in the HA package"
                # The two packaged custom integrations must be present.
                cont(f"test -d {ccd}/audiconnect && test -d {ccd}/easee")
              '';
            };
          };

          checks = evalChecks // {
            # Inventory-level DNS invariant: the terraform/dns config writes one
            # A record per service and one CNAME per alias, keyed by name. Two
            # services claiming the same name (or a canonical name colliding
            # with an alias) would silently overwrite the other record, so fail
            # the eval instead.
            dns-zone =
              let
                names = lib.concatMap (
                  name:
                  let
                    svc = inv.services.${name};
                  in
                  lib.optionals (svc.dns != [ ]) (
                    [ name ] ++ lib.filter (alias: alias != name && alias != "ns1") svc.dns
                  )
                ) (builtins.attrNames inv.services);
                duplicate = lib.filter (name: builtins.length (lib.filter (x: x == name) names) > 1) (
                  lib.unique names
                );
              in
              if duplicate != [ ] then
                throw "duplicate DNS names in inventory: ${lib.concatStringsSep ", " duplicate}"
              else
                pkgs.runCommand "dns-zone" { } "touch $out";

            # Every service must have an explicit placement in every env. The
            # runtime `hostFor` already throws on a miss; this makes the
            # invariant visible in `nix flake check` with the full list.
            placement-complete =
              let
                missing = lib.concatMap (
                  env:
                  lib.concatMap (svc: lib.optional (!(inv.envs.${env}.placement ? ${svc})) "${env}/${svc}") (
                    builtins.attrNames inv.services
                  )
                ) (builtins.attrNames inv.envs);
              in
              if missing != [ ] then
                throw "inventory: missing placement entries: ${lib.concatStringsSep ", " missing}"
              else
                pkgs.runCommand "placement-complete" { } "touch $out";

            # The OS layer must resolve services by name. A build-time IP in a
            # guest or observer silently breaks placement moves.
            no-ipfor-in-guests =
              pkgs.runCommand "no-ipfor-in-guests"
                {
                  nativeBuildInputs = [ pkgs.gnugrep ];
                  src = self;
                }
                ''
                  cd "$src"
                  if grep -R --line-number 'ipFor' guests; then
                    echo "guests/ must not bake placement IPs; use local.domain names" >&2
                    exit 1
                  fi
                  touch $out
                '';

            # Trust material must come from `config.local.*`, not a repo-relative
            # path. A hard-coded `../../certs/root_ca.crt` would silently make a
            # dev guest trust (and a dev step-ca run) the homelab CA.
            trust-paths =
              pkgs.runCommand "trust-paths"
                {
                  nativeBuildInputs = [ pkgs.gnugrep ];
                  src = self;
                }
                ''
                  cd "$src"
                  if grep -R --line-number -E '\.\./\.\./(certs|secrets)/' guests; then
                    echo "guests/ must use config.local.caRoot/caIntermediate/secretsDir" >&2
                    exit 1
                  fi
                  touch $out
                '';

            # The manifest is the cross-repo contract. Check both envs, not just
            # the default, so a placement typo cannot hide in dev.
            contract-manifest =
              let
                expected = toString (builtins.length contract.serviceNames);
                homelab = pkgs.writeText "manifest-homelab.json" (builtins.toJSON (contract.manifest "homelab"));
                dev = pkgs.writeText "manifest-dev.json" (builtins.toJSON (contract.manifest "dev"));
                check = file: ''
                  jq -e --argjson expected ${expected} '
                    .schemaVersion == 1 and
                    (.services | length) == $expected and
                    ([.services[].host] - (.hosts | keys)) == [] and
                    (([.services[].dns[]] | length) == ([.services[].dns[]] | unique | length))
                  ' ${file}
                '';
              in
              pkgs.runCommand "contract-manifest"
                {
                  nativeBuildInputs = [ pkgs.jq.bin ];
                }
                ''
                  set -e
                  ${check homelab}
                  ${check dev}
                  touch $out
                '';

            # The dev process graph is generated from the same manifest. Validate
            # the rendered config with process-compose itself, then assert every
            # service has a verify process.
            process-compose-validate =
              let
                cfg = pkgs.writeText "process-compose-dev.json" (builtins.toJSON (contract.processCompose "dev"));
                verifies = lib.concatStringsSep " " (map (name: "verify-${name}") contract.serviceNames);
              in
              pkgs.runCommand "process-compose-validate"
                {
                  nativeBuildInputs = [
                    pkgs.jq.bin
                    (lib.getBin pkgs.process-compose)
                  ];
                }
                ''
                  set -e
                  for n in ${verifies}; do
                    jq -e --arg n "$n" '.processes | has($n)' ${cfg} >/dev/null
                  done
                  export HOME=$TMPDIR
                  export PC_DISABLE_DOTENV=1
                  process-compose --dry-run --no-server --tui=false \
                    --log-file "$TMPDIR/process-compose.log" -f ${cfg}
                  touch $out
                '';

            # Evaluate the generated guest test without building it (the test
            # itself needs a KVM-capable aarch64-linux builder).
            guest-test-eval =
              let
                test = import ./lib/guest-test.nix {
                  inherit lib;
                  pkgs = nixpkgs.legacyPackages.aarch64-linux;
                  name = "example";
                  modules = (mkGuest "dev" "example" { test = true; }).modules;
                  specialArgs = builtins.removeAttrs (mkGuest "dev" "example" { test = true; }).specialArgs [
                    "name"
                  ];
                };
              in
              builtins.deepSeq test.drvPath (pkgs.runCommand "guest-test-eval" { } "touch $out");

            # Evaluate the layer-2 container tests without building them (the
            # tests boot VMs and need a builder; nix flake check must stay
            # cheap). The derivations are forced so config errors surface at
            # eval time.
            container-test-eval =
              let
                tests = lib.genAttrs [
                  "container-test-mosquitto"
                  "container-test-backup"
                  "container-test-home-assistant"
                ] (name: self.packages.aarch64-linux.${name});
              in
              builtins.deepSeq (lib.mapAttrs (_: t: t.drvPath) tests) (
                pkgs.runCommand "container-test-eval" { } "touch $out"
              );

            # The dev env must not share the homelab root/intermediate or secret
            # directory. This is an eval-time invariant; the dev age key itself
            # stays outside the repo.
            dev-trust =
              let
                prod = self.nixosConfigurations.step-ca.config.local;
                dev = self.nixosConfigurations.step-ca-dev.config.local;
                badDevTrust = lib.filter (
                  name: self.nixosConfigurations."${name}-dev".config.security.pki.certificateFiles != [ dev.caRoot ]
                ) workloads;
                badProdTrust = lib.filter (
                  name: self.nixosConfigurations.${name}.config.security.pki.certificateFiles != [ prod.caRoot ]
                ) workloads;
              in
              if builtins.readFile prod.caRoot == builtins.readFile dev.caRoot then
                throw "dev reuses the homelab root CA"
              else if builtins.readFile prod.caIntermediate == builtins.readFile dev.caIntermediate then
                throw "dev reuses the homelab intermediate CA"
              else if toString prod.secretsDir == toString dev.secretsDir then
                throw "dev reuses the homelab secrets directory"
              else if badDevTrust != [ ] then
                throw "dev guests do not trust exactly the dev root: ${lib.concatStringsSep ", " badDevTrust}"
              else if badProdTrust != [ ] then
                throw "homelab guests do not trust exactly the homelab root: ${lib.concatStringsSep ", " badProdTrust}"
              else
                pkgs.runCommand "dev-trust" { } "touch $out";

            # Aggregate, so `nix flake check` / `task check` still covers every
            # workload. It just builds the per-workload checks.
            eval-all = pkgs.linkFarm "eval-all" (
              map (name: {
                name = name;
                path = evalChecks.${name};
              }) checkAttrs
            );

            # The orchestration shell lives outside `nix fmt`; lint it.
            shellcheck =
              pkgs.runCommand "shellcheck"
                {
                  nativeBuildInputs = [ pkgs.shellcheck ];
                  src = self;
                }
                ''
                  cd "$src"
                  shellcheck scripts/*.sh
                  touch $out
                '';

            # systemd-journal-remote rejects SplitMode=none unless --output is
            # a file (not a directory). Keep that semantic check close to the
            # service definition so a typo cannot repeat the failed deploy.
            journal-remote-args =
              let
                exec =
                  self.nixosConfigurations.monitoring.config.systemd.services.journal-remote.serviceConfig.ExecStart;
              in
              if
                lib.hasInfix "--split-mode=none" exec && lib.match ".*--output=[^ ]*\\.journal( |$).*" exec == null
              then
                throw "journal-remote: --split-mode=none requires --output=FILE"
              else
                pkgs.runCommand "journal-remote-args" { } "touch $out";

            # Formatting gate, matching `nix fmt`.
            fmt =
              pkgs.runCommand "fmt-check"
                {
                  nativeBuildInputs = [
                    pkgs.fd
                    pkgs.nixfmt
                  ];
                  src = self;
                }
                ''
                  cd "$src"
                  fd --extension nix --exec nixfmt --check {}
                  touch $out
                '';
          };
        };
    };
}
