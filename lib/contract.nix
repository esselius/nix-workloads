{ lib, inv }:
let
  schemaVersion = 1;
  serviceNames = builtins.attrNames inv.services;
  envCfg = env: inv.envs.${env};
  fqdn = env: alias: "${alias}.${(envCfg env).zone}";

  service =
    env: name:
    let
      svc = inv.services.${name};
      host = inv.hostFor env name;
      hostCfg = (envCfg env).hosts.${host};
    in
    {
      inherit name host;
      address = "${hostCfg.subnet}.${toString svc.ip}";
      dns = map (alias: fqdn env alias) svc.dns;
      https = svc.https or false;
      lan = svc.lan or null;
      memory = inv.memory.${name} or null;
      metrics = inv.metrics.${name} or null;
    };

  manifest =
    env:
    let
      cfg = envCfg env;
    in
    {
      inherit schemaVersion env;
      zone = cfg.zone;
      realm = cfg.realm;
      defaultHost = cfg.defaultHost;
      dnsAddress = cfg.hosts.${cfg.defaultHost}.dnsAddress or null;
      hosts = lib.mapAttrs (name: host: {
        inherit name;
        remote = host.remote;
        subnet = host.subnet;
        bridge = host.bridge;
        pool = host.pool;
        dnsAddress = host.dnsAddress or null;
        colimaProfile = host.colimaProfile or null;
      }) cfg.hosts;
      services = lib.genAttrs serviceNames (service env);
    };

  processCompose =
    env:
    if env != "dev" then
      throw "process-compose is only defined for the dev env"
    else
      let
        cfg = envCfg env;
        profile = cfg.hosts.${cfg.defaultHost}.colimaProfile or "dev";
        step = command: deps: {
          inherit command;
          availability.restart = "no";
          depends_on = lib.genAttrs deps (_: {
            condition = "process_completed_successfully";
          });
        };
        verify = name: step "ENV=dev task verify -- ${name}" [ "deploy" ];

        # Layer-2 interaction checks (bead nix-workloads-udk): behaviour, not
        # just systemd state. Only guests with checks in
        # scripts/interaction-check.sh; the script skips the rest.
        interactionServices = [
          "backup"
          "home-assistant"
          "mosquitto"
        ];
        interaction = name: step "ENV=dev task interaction -- ${name}" [ "verify-${name}" ];
      in
      {
        version = "0.5";
        name = "nix-workloads-${env}";
        processes = {
          colima =
            step "colima start --profile ${profile} --runtime incus --cpus 4 --memory 8 --disk 100"
              [ ];
          dev-age-key = step "task dev-age-key" [ "colima" ];
          bootstrap = step "task dev-bootstrap" [ "dev-age-key" ];
          dns = step "ENV=dev tf dns apply -auto-approve" [ "bootstrap" ];
          resolver = step "scripts/dev-resolver-colima.sh ${env}" [ "dns" ];
          deploy = step "ENV=dev task deploy-all" [ "resolver" ];
          status = step "task dev-status" [ "deploy" ];
          # The heavy end of layer 2: restic check + restore for every
          # backed-up guest. Off unless RUN_RESTORE_TEST=1 so the default
          # loop stays fast (see README "Interaction checks").
          interaction-restore-test =
            step
              "if [ \"\${RUN_RESTORE_TEST:-0}\" = 1 ]; then ENV=dev task restore-test; else echo 'restore-test skipped (set RUN_RESTORE_TEST=1)'; fi"
              [ "deploy" ];
        }
        // lib.listToAttrs (
          map (name: {
            name = "verify-${name}";
            value = verify name;
          }) serviceNames
        )
        // lib.listToAttrs (
          map (name: {
            name = "interaction-${name}";
            value = interaction name;
          }) interactionServices
        );
      };
in
{
  inherit
    schemaVersion
    manifest
    processCompose
    serviceNames
    ;
}
