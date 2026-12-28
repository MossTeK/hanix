{ pkgs, ... }:

{
  name = "hanix-agent-supervision";
  nodes.machine = { ... }: {
    imports = [
      ../nix/modules/agent.nix
      (import ../nix/modules/application.nix { name = "fixture"; })
    ];
    services.hanix.hanixapp.fixture = {
      enabled = true;
      mainUnit = "hanix-agent-failed-fixture.service";
      units = [ "hanix-agent-failed-fixture.service" ];
    };
    services.hanix.agent = {
      enable = true;
      command = [ "${pkgs.coreutils}/bin/sleep" "infinity" ];
    };
    systemd.services.hanix-agent-failed-fixture.serviceConfig = {
      ExecStart = "${pkgs.coreutils}/bin/false";
      Restart = "no";
    };
  };
  testScript = ''
    machine.wait_for_unit("hanix-agent.service")
    machine.succeed("systemctl is-active hanix-agent.service")
    machine.succeed("systemctl start hanix-agent-failed-fixture.service || true")
    machine.wait_until_succeeds("systemctl is-failed hanix-agent-failed-fixture.service")
    machine.succeed(
        "runuser -u hanix-agent -- systemctl reset-failed hanix-agent-failed-fixture.service"
    )
    machine.succeed(
        "runuser -u hanix-agent -- systemctl start hanix-agent-failed-fixture.service || true"
    )
    machine.wait_until_succeeds("systemctl is-failed hanix-agent-failed-fixture.service")
    machine.succeed("systemctl restart hanix-agent.service")
    machine.wait_for_unit("hanix-agent.service")
    machine.succeed("systemctl is-active hanix-agent.service")
  '';
}
