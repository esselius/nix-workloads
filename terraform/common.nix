{ lib, config, ... }:
let
  inv = import ../inventory.nix;
  envCfg = inv.envs.${config.local.env};
  host = envCfg.hosts.${config.local.host};
in
{
  # Which env this terranix config targets. The homelab is the default; a
  # `terraform/envs/dev.nix` module sets `local.env = "dev"`. Everything
  # below (bridge, pool, incus remote, LAN NIC) is derived from the inventory
  # so a workload's terraform never encodes a physical host.
  options.local.env = lib.mkOption {
    type = lib.types.str;
    default = "homelab";
    description = "Environment (key into inventory.nix).";
  };

  # The workload whose placement decides which host this terranix config
  # targets. The flake sets it per workload; the guest-less DNS config leaves it
  # null and therefore uses the env's default host.
  options.local.workload = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    description = "Workload name used to resolve the placed host (null = infra).";
  };

  # The placed incus host. Derived from inventory placement so bridge, pool,
  # remote and LAN parent all come from the host that will actually run the
  # workload, never from a global default.
  options.local.host = lib.mkOption {
    type = lib.types.str;
    default =
      if config.local.workload != null then
        inv.hostFor config.local.env config.local.workload
      else
        envCfg.defaultHost;
    description = "Incus host key from inventory, derived from placement.";
  };

  # Managed incus bridge workloads attach to.
  options.local.vpnBridge = lib.mkOption {
    type = lib.types.str;
    description = "Managed incus bridge that workloads attach to.";
  };

  # Physical uplink the macvlan `eth1` children are created on. Board-specific:
  # the Pi 5 vendor kernel/DTB names the wired NIC `end0`, not `eth0`.
  options.local.lanParent = lib.mkOption {
    type = lib.types.str;
    default = host.lanParent or "end0";
    description = "Host NIC that LAN-reachable macvlan interfaces are created on.";
  };

  # incus storage pool backing workload data volumes (persistent state).
  options.local.storagePool = lib.mkOption {
    type = lib.types.str;
    description = "incus storage pool for workload data volumes.";
  };

  # The macvlan `eth1` LAN NIC some workloads carry (homelab only).
  options.local.lan.enable = lib.mkOption {
    type = lib.types.bool;
    description = "Attach the macvlan eth1 LAN NIC.";
  };

  # Incus-native snapshot settings for custom data volumes (and the step-ca
  # instance, whose state lives on the rootfs). These are rollback points, not
  # backups: they stay on the same pool and are crash-consistent. The restic
  # jobs remain the off-host, application-consistent backup. See README
  # "Rollback snapshots (incus)".
  options.local.snapshotPolicies = lib.mkOption {
    type = lib.types.attrsOf (lib.types.attrsOf lib.types.str);
    description = "Reusable incus `snapshots.*` config maps, keyed by policy name.";
  };

  # Which incus server OpenTofu drives, from the env's host in the inventory.
  options.local.incus = {
    defaultRemote = lib.mkOption {
      type = lib.types.str;
      description = "incus remote the provider uses by default.";
    };
    remote = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      description = "Inline remotes declared to the provider (empty = use ~/.config/incus).";
    };
    generateClientCertificates = lib.mkOption {
      type = lib.types.bool;
    };
    acceptRemoteCertificate = lib.mkOption {
      type = lib.types.bool;
    };
  };

  config = {
    local.vpnBridge = lib.mkDefault host.bridge;
    local.storagePool = lib.mkDefault host.pool;
    local.lan.enable = lib.mkDefault (config.local.env == "homelab");

    local.incus.defaultRemote = lib.mkDefault host.remote;
    # The homelab remotes are declared inline (the Mac has no local incus
    # daemon); `dev` uses whatever the local `colima` remote is configured to
    # be. Every host's UI URL is also its API endpoint.
    local.incus.remote = lib.mkDefault (
      if config.local.env == "homelab" then
        lib.mapAttrsToList (name: url: {
          inherit name;
          address = lib.removeSuffix "/" url;
          authentication_type = "tls";
        }) (envCfg.incusUis or { })
      else
        [ ]
    );
    local.incus.generateClientCertificates = lib.mkDefault (config.local.env == "homelab");
    local.incus.acceptRemoteCertificate = lib.mkDefault true;

    # `snapshots.pattern` is a Pongo2 template; format the timestamp so the
    # generated names are valid incus snapshot names. Scheduled snapshots are
    # taken before the restic job (03:30 + up to 1h jitter) and are pruned by
    # incus after their expiry. The backup repo gets a longer window than the
    # workload volumes; the metrics/logs volume is weekly because its TSDB/Loki
    # churn is large and its history is regenerable.
    local.snapshotPolicies = {
      daily = {
        "snapshots.schedule" = "15 2 * * *";
        "snapshots.expiry" = "7d";
        "snapshots.pattern" = "snap-{{ creation_date|date:'2006-01-02_15-04-05' }}";
      };
      weekly = {
        "snapshots.schedule" = "30 2 * * 0";
        "snapshots.expiry" = "14d";
        "snapshots.pattern" = "snap-{{ creation_date|date:'2006-01-02_15-04-05' }}";
      };
      backup = {
        "snapshots.schedule" = "0 5 * * *";
        "snapshots.expiry" = "14d";
        "snapshots.pattern" = "snap-{{ creation_date|date:'2006-01-02_15-04-05' }}";
      };
    };

    terraform.required_providers.incus = {
      source = "lxc/incus";
      version = "~> 1.2";
    };

    # The Mac is the OpenTofu client. It has no incus daemon of its own, so the
    # remote is declared inline (rather than relying on an out-of-band
    # ~/.config/incus/config.yml entry). The provider reuses/generates the
    # client certificate in ~/.config/incus and accepts the server certificate
    # on first contact.
    #
    # Prerequisite: the Mac's client cert must be trusted by the host. See the
    # README ("Prerequisites") - the host's local.incus.tls.clientCertificates
    # lives in github.com/esselius/nix-homelab-hosts.
    provider.incus = {
      generate_client_certificates = config.local.incus.generateClientCertificates;
      accept_remote_certificate = config.local.incus.acceptRemoteCertificate;
      default_remote = config.local.incus.defaultRemote;
      remote = config.local.incus.remote;
    };

    # The provider resolves resources against the Incus client's configured
    # default remote, not the provider block's `default_remote`. Set the remote
    # on this workload's instance explicitly so placement is actually honoured.
    resource.incus_instance = lib.optionalAttrs (config.local.workload != null) {
      ${lib.replaceStrings [ "-" ] [ "_" ] config.local.workload} = {
        remote = config.local.incus.defaultRemote;
      };
    };

    # Same for the custom data volumes. Keep this map in sync with the volume
    # resources in terraform/<name>; a stateful move must create the volume on
    # the placed host, never on the client's default remote.
    resource.incus_storage_volume =
      let
        volumes = {
          attic = [ "attic_data" ];
          backup = [ "backup_data" ];
          home-assistant = [
            "home_assistant_data"
            "home_assistant_postgres"
          ];
          kanidm = [ "kanidm_data" ];
          monitoring = [ "monitoring_data" ];
          node-red = [ "node_red_data" ];
          zigbee2mqtt = [ "zigbee2mqtt_data" ];
        };
      in
      lib.genAttrs
        (if config.local.workload == null then [ ] else volumes.${config.local.workload} or [ ])
        (_: {
          remote = config.local.incus.defaultRemote;
        });
  };
}
