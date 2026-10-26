{
  lib,
  pkgs,
  name,
  modules,
  specialArgs ? { },
  expectedUnit ? null,
}:
pkgs.testers.nixosTest {
  name = "guest-${name}";
  nodes.machine = { modulesPath, ... }: {
    disabledModules = [ "${modulesPath}/virtualisation/lxc-container.nix" ];
    imports = modules;
    _module.args = specialArgs;
    boot.isContainer = false;
  };
  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.succeed("systemctl is-system-running")
    machine.succeed("systemctl is-active sshd.service")
  ''
  + lib.optionalString (expectedUnit != null) ''
    machine.succeed("systemctl is-active ${expectedUnit}")
  '';
}
