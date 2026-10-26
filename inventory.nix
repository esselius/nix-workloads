# The single source of truth for *where* each workload runs and *where* it is
# addressed. Two dimensions, kept deliberately separate:
#
#   * an "env" is a logical environment - one DNS zone and one address space
#     (the homelab on the Pi, or `dev` on a local incus VM);
#   * within an env, "hosts" are the incus servers and "placement" maps a
#     service to a host.
#
# Workloads never learn which host runs a dependency: they reference names
# (`mosquitto.${config.local.domain}`) and the host DNS zone resolves them to
# wherever the service is placed. Moving a service between hosts is therefore a change to
# `placement` (and its A record), never to the workloads themselves.
#
# An env's `zone` is a *flat* namespace: there is no per-host suffix. Two hosts
# in one env simply occupy different subnets, and a service has one name.
let
  envs = {
    homelab = {
      zone = "int.esselius.dev";
      # Kanidm's identity realm, independent of where its URL lives.
      realm = "int.esselius.dev";
      defaultHost = "rpi5-8gb";
      # The router's WireGuard address. It is the source of the syslog feed the
      # monitoring workload accepts (and the only source the firewall allows).
      routerAddress = "10.6.0.1";
      # The router's web UI is only bound to its LAN address.
      routerUi = "https://192.168.50.1:8443/";
      # Browser URLs of the hosts' Incus web UIs (client-cert auth), keyed by
      # host name. A host can publish its UI before it is added to `hosts`.
      incusUis = {
        rpi5-8gb = "https://rpi5-8gb.x.esselius.dev:8443/";
        rpi5-4gb = "https://rpi5-4gb.x.esselius.dev:8443/";
      };
      hosts = {
        rpi5-8gb = {
          remote = "rpi5-8gb";
          subnet = "10.43.0";
          bridge = "incusbr-vpn";
          pool = "default";
          # Host-level Unbound resolver (modules/dns.nix in nix-homelab-hosts).
          # It listens on the WireGuard address, not the Incus bridge.
          dnsAddress = "10.6.0.3";
        };
        rpi5-4gb = {
          remote = "rpi5-4gb";
          subnet = "10.43.1";
          bridge = "incusbr-vpn";
          pool = "default";
          # Host-level Unbound resolver (see nix-homelab-hosts). Guests still
          # use the env's default resolver unless per-host DNS is wired up.
          dnsAddress = "10.6.0.5";
        };
      };
      # Every service is placed explicitly. There is deliberately no fallback:
      # a missing entry fails evaluation instead of silently landing on the
      # default host. Everything runs on rpi5-8gb; rpi5-4gb is kept as a spare
      # host (see README "Known risks" for the co-location trade-off).
      placement = {
        edge = "rpi5-8gb";
        example = "rpi5-8gb";
        mosquitto = "rpi5-8gb";
        monitoring = "rpi5-8gb";
        kanidm = "rpi5-8gb";
        step-ca = "rpi5-8gb";
        node-red = "rpi5-8gb";
        zigbee2mqtt = "rpi5-8gb";
        backup = "rpi5-8gb";
        home-assistant = "rpi5-8gb";
        attic = "rpi5-8gb";
        homepage = "rpi5-8gb";
      };
    };

    dev = {
      zone = "dev.int.esselius.dev";
      realm = "int.esselius.dev";
      defaultHost = "colima";
      hosts = {
        colima = {
          # Colima's incus remote for a profile named `<profile>` is
          # `colima-<profile>` (the default profile is just `colima`) - read it
          # from `incus remote list` after `colima start --profile dev`.
          remote = "colima-dev";
          subnet = "10.60.0";
          bridge = "incusbr-vpn";
          pool = "default";
          # Colima's management address, where the dev host Unbound listens.
          # Guests get it via DHCP; it is also the zone's ns1 address. Replaced
          # by a stable address on the NixOS host VM.
          dnsAddress = "192.168.64.36";
          # `colima status --profile <colimaProfile> --json`.
          colimaProfile = "dev";
        };
        # Second VM for cross-host/failure trials. No dnsAddress: its bridge
        # points at dev-a's Unbound for now; per-host DNS is the next step.
        colima-b = {
          remote = "colima-dev-b";
          subnet = "10.61.0";
          bridge = "incusbr-vpn";
          pool = "default";
          colimaProfile = "dev-b";
        };
      };
      # Same explicit set as homelab. All land on the default dev host until a
      # trial moves one; `hostFor` has no fallback.
      placement = {
        edge = "colima";
        example = "colima";
        mosquitto = "colima";
        monitoring = "colima";
        kanidm = "colima";
        step-ca = "colima";
        node-red = "colima";
        zigbee2mqtt = "colima";
        backup = "colima";
        home-assistant = "colima";
        attic = "colima";
        homepage = "colima";
      };
    };
  };

  # Keyed by directory name under terraform/ and guests/. `dns` lists the names
  # that resolve to the service (aliases included); `[]` means "no A record".
  # `https = true` marks services the dev `edge` ingress should route TLS to.
  services = {
    edge = {
      ip = 9;
      dns = [ ];
    };
    example = {
      ip = 10;
      dns = [ ];
    };
    mosquitto = {
      ip = 11;
      dns = [ "mosquitto" ];
      # Static LAN address on the macvlan eth1 NIC (outside the router's DHCP
      # pool, which ends at 192.168.50.100).
      lan = "192.168.50.150/24";
    };
    monitoring = {
      ip = 12;
      dns = [ "monitoring" ];
      https = true;
    };
    kanidm = {
      ip = 13;
      dns = [ "idm" ];
      https = true;
    };
    step-ca = {
      ip = 15;
      dns = [ "step-ca" ];
    };
    node-red = {
      ip = 16;
      dns = [ "node-red" ];
      https = true;
    };
    zigbee2mqtt = {
      ip = 17;
      dns = [ "zigbee2mqtt" ];
      https = true;
    };
    backup = {
      ip = 18;
      dns = [ "backup" ];
    };
    home-assistant = {
      ip = 19;
      dns = [ "home-assistant" ];
      https = true;
      # Static LAN address for discovery of LAN devices (cast/homekit/zeroconf).
      lan = "192.168.50.151/24";
    };
    attic = {
      ip = 20;
      dns = [ "cache" ];
      https = true;
    };
    homepage = {
      ip = 21;
      dns = [ "homepage" ];
      https = true;
    };
  };

  # Per-workload container memory allocation, keyed by service. `limit` is the
  # hard cgroup max the instance may use (page cache included, so it can be
  # above anonymous usage); `swap` allows that much zram-backed swap on top;
  # `oomPriority` is the Incus OOM adjustment (-1000..1000). The shared
  # `container` profile remains the fallback for anything not listed here.
  memory = {
    edge = {
      limit = "256MiB";
      swap = "64MiB";
      oomPriority = "0";
    };
    example = {
      limit = "256MiB";
      swap = "64MiB";
      oomPriority = "0";
    };
    mosquitto = {
      limit = "448MiB";
      swap = "64MiB";
      oomPriority = "-300";
    };
    monitoring = {
      limit = "2048MiB";
      swap = "256MiB";
      oomPriority = "100";
    };
    kanidm = {
      limit = "384MiB";
      swap = "128MiB";
      oomPriority = "-200";
    };
    step-ca = {
      limit = "512MiB";
      swap = "128MiB";
      oomPriority = "-200";
    };
    node-red = {
      limit = "384MiB";
      swap = "128MiB";
      oomPriority = "0";
    };
    zigbee2mqtt = {
      limit = "1024MiB";
      swap = "128MiB";
      oomPriority = "-200";
    };
    backup = {
      limit = "448MiB";
      swap = "64MiB";
      oomPriority = "300";
    };
    home-assistant = {
      limit = "1280MiB";
      swap = "256MiB";
      oomPriority = "-200";
    };
    attic = {
      limit = "384MiB";
      swap = "128MiB";
      oomPriority = "300";
    };
    homepage = {
      limit = "384MiB";
      swap = "128MiB";
      oomPriority = "0";
    };
  };

  # Central-scrape metadata for guests in `light` monitoring mode: `node`
  # enables the guest's node_exporter target, `app` is the guest's application
  # exporter (`port` plus optional `path` and `job`), `restic` is the
  # restic-exporter on :9753. Services not listed here keep the per-guest
  # Alloy and its local scrapes.
  metrics = {
    attic = {
      node = true;
    };
    backup = {
      node = true;
    };
    homepage = {
      node = true;
    };
    kanidm = {
      node = true;
      restic = true;
    };
    mosquitto = {
      node = true;
      app = {
        port = 9234;
        job = "mosquitto";
      };
    };
    node-red = {
      node = true;
    };
    step-ca = {
      node = true;
      restic = true;
    };
    zigbee2mqtt = {
      node = true;
      restic = true;
      app = {
        port = 9000;
        job = "zigbee2mqtt";
      };
    };
  };

  # No fallback: placement is part of the service contract. A missing entry is
  # an evaluation error, not an accidental deployment to the default host.
  hostFor =
    env: service:
    envs.${env}.placement.${service} or (throw "inventory: no placement for '${service}' in '${env}'");
in
{
  inherit
    envs
    services
    memory
    metrics
    hostFor
    ;

  # The env's DNS zone (also the guests' `local.domain`).
  zoneFor = env: envs.${env}.zone;

  # IPv4 address of a service in an env, from its host's subnet + last octet.
  ipFor =
    env: service:
    "${envs.${env}.hosts.${hostFor env service}.subnet}.${toString services.${service}.ip}";
}
