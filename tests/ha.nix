{ pkgs, hanixPackage }:

let
  revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
  port = 8090;
  unit = "hanix-fixture.service";
  app = {
    schemaVersion = 1;
    instanceId = "hanix-fixture";
    appId = "hanix.fixture";
    version = "1.0.0";
    package = toString (pkgs.writeShellScriptBin "hanix-fixture" "exit 0");
    appType = "singleton";
    units = [ unit ];
    mainUnit = unit;
    inherit port;
    readiness = "http";
    readinessPath = "/ready";
    startupTimeout = 15;
    shutdownTimeout = 5;
    resources = { cpuShares = 10; memoryBytes = 33554432; };
    dependencies = [ ];
    storage = [ ];
    storageRequired = false;
    capabilities = { sso = false; storage = false; vip = true; web = true; };
    web = { enable = true; domain = "fixture.test"; serveVip = true; };
    sso = { enable = false; provider = null; };
  };
  appSpec = app // {
    specDigest = builtins.hashString "sha256" (builtins.toJSON app);
  };
  fixture = pkgs.writeText "hanix-fixture-server.py" ''
    import os
    from http.server import BaseHTTPRequestHandler, HTTPServer

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path not in ("/ready", "/owner"):
                self.send_error(404)
                return
            body = b"ready" if self.path == "/ready" else os.environ["FIXTURE_NODE"].encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    HTTPServer(("0.0.0.0", ${toString port}), Handler).serve_forever()
  '';
  desired = {
    schemaVersion = 1;
    inherit revision;
    applications = [ (appSpec // { eligibleNodes = [ "worker-a" "worker-b" ]; }) ];
    nodes = [
      { hostname = "controller"; role = "master"; groups = [ "common" "masters" ]; applications = [ ]; }
      { hostname = "worker-a"; role = "slave"; groups = [ "common" "slaves" ]; applications = [ "hanix-fixture" ]; }
      { hostname = "worker-b"; role = "slave"; groups = [ "common" "slaves" ]; applications = [ "hanix-fixture" ]; }
    ];
  };
  worker = name: address: peer: priority: { ... }: {
    imports = [ ../nix/modules/agent.nix (import ../nix/modules/application.nix { name = "hanix-fixture"; }) ];
    networking.hostName = name;
    virtualisation.vlans = [ 1 ];
    networking.useDHCP = false;
    networking.interfaces.eth1.ipv4.addresses = [ { inherit address; prefixLength = 24; } ];
    networking.extraHosts = ''
      192.0.2.10 controller
      192.0.2.11 worker-a
      192.0.2.12 worker-b
    '';
    networking.firewall.enable = false;
    environment.systemPackages = [ pkgs.etcd pkgs.curl pkgs.iptables pkgs.jq ];
    environment.etc."hanix/fleet-revision".text = revision;
    environment.etc."hanix/apps/hanix-fixture.json".text = builtins.toJSON appSpec;
    services.hanix.hanixapp.hanix-fixture = {
      enabled = true;
      units = [ unit ];
      mainUnit = unit;
      inherit port;
      readiness = "http";
      readinessPath = "/ready";
      startupTimeout = 15;
    };
    services.hanix.agent = {
      enable = true;
      command = [
        "${hanixPackage}/bin/hanix-agent"
        "--node-id" name
        "--hostname" name
        "--role" "slave"
        "--address" address
        "--endpoint" "controller"
        "--interval" "1"
      ];
    };
    systemd.services.hanix-agent = {
      after = [ "network-online.target" ];
      environment.PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION = "python";
    };
    systemd.services.hanix-fixture = {
      description = "Scheduler-controlled HaNix integration fixture";
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python ${fixture}";
        Restart = "no";
        Environment = "FIXTURE_NODE=${name}";
      };
    };
    systemd.services.postgresql = {
      description = "Disposable Keepalived health fixture";
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
    };
    services.caddy = {
      enable = true;
      globalConfig = "admin 127.0.0.1:2019\n";
      virtualHosts."fixture.test".extraConfig = ''
        tls internal
        respond "route unavailable" 503
      '';
    };
    services.keepalived = {
      enable = true;
      extraConfig = ''
        global_defs {
          script_user root
          enable_script_security
        }
        vrrp_script postgresql_health {
          script "${pkgs.systemd}/bin/systemctl is-active --quiet postgresql.service"
          interval 1
          fall 1
          rise 1
          weight 20
        }
        vrrp_instance HANIX {
          state ${if name == "worker-a" then "MASTER" else "BACKUP"}
          interface eth1
          unicast_src_ip ${address}
          unicast_peer { ${peer} }
          virtual_router_id 60
          priority ${toString priority}
          advert_int 1
          virtual_ipaddress { 192.0.2.20/24 }
          track_script { postgresql_health }
        }
      '';
    };
  };
in
{
  name = "hanix-scheduler-controlled-systemd-ha";
  nodes = {
    controller = { ... }: {
      imports = [ ../nix/modules/etcd.nix ];
      networking.hostName = "controller";
      virtualisation.vlans = [ 1 ];
      networking.useDHCP = false;
      networking.interfaces.eth1.ipv4.addresses = [ { address = "192.0.2.10"; prefixLength = 24; } ];
      networking.extraHosts = ''
        192.0.2.10 controller
        192.0.2.11 worker-a
        192.0.2.12 worker-b
      '';
      networking.firewall.enable = false;
      environment.systemPackages = [ pkgs.etcd pkgs.jq ];
      environment.etc."hanix/fleet-revision".text = revision;
      environment.etc."hanix/desired-manifest.json".text = builtins.toJSON desired;
      services.hanix.etcd = {
        enable = true;
        name = "controller";
        initialCluster = "controller=http://192.0.2.10:2380";
        initialState = "new";
        clientUrl = "http://192.0.2.10:2379";
        peerUrl = "http://192.0.2.10:2380";
      };
      systemd.services.hanix-controller = {
        description = "HaNix integration test controller";
        after = [ "hanix-etcd.service" ];
        requires = [ "hanix-etcd.service" ];
        serviceConfig = {
          ExecStart = "${hanixPackage}/bin/hanix-controller --controller-id controller --session-id integration-controller --interval 1";
          Environment = "PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python";
          Restart = "on-failure";
          RestartSec = 1;
        };
      };
    };
    worker-a = worker "worker-a" "192.0.2.11" "192.0.2.12" 110;
    worker-b = worker "worker-b" "192.0.2.12" "192.0.2.11" 100;
  };
  testScript = ''
    import json
    import time

    start_all()
    controller.wait_for_unit("hanix-etcd.service", timeout=60)
    worker_a.wait_for_unit("hanix-agent.service", timeout=60)
    worker_b.wait_for_unit("hanix-agent.service", timeout=60)
    for machine in [worker_a, worker_b]:
        machine.wait_for_unit("caddy.service", timeout=60)
        machine.wait_for_unit("keepalived-boot-delay.timer", timeout=20)
        machine.wait_until_succeeds("systemctl is-active --quiet keepalived.service", timeout=30)
        machine.wait_for_unit("postgresql.service", timeout=60)
    for machine in [worker_a, worker_b]:
        machine.succeed("test $(systemctl show hanix-fixture.service -p LoadState --value) = loaded")
        machine.succeed("test -z $(systemctl show hanix-fixture.service -p WantedBy --value)")
        machine.succeed("! systemctl is-active --quiet hanix-fixture.service")
    controller.succeed("! systemctl is-active --quiet hanix-controller.service")

    controller.succeed("systemctl start hanix-controller.service")
    controller.wait_for_unit("hanix-controller.service", timeout=60)

    def active_workers():
        return [machine for machine in [worker_a, worker_b]
                if machine.succeed("systemctl is-active hanix-fixture.service || true").strip() == "active"]

    def wait_for_owner(previous=None, timeout=60):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            active = active_workers()
            if len(active) > 1:
                raise AssertionError("fixture service ran on both workers")
            if len(active) == 1 and active[0] is not previous:
                active[0].wait_until_succeeds("curl -fsS http://127.0.0.1:${toString port}/ready", timeout=10)
                return active[0]
            time.sleep(1)
        raise AssertionError("scheduler did not produce one ready owner")

    owner = wait_for_owner()
    node_name = lambda machine: "worker-a" if machine is worker_a else "worker-b"
    address_for = {"worker-a": "192.0.2.11", "worker-b": "192.0.2.12"}
    assignment = lambda: controller.succeed(
        "${pkgs.etcd}/bin/etcdctl --endpoints=http://192.0.2.10:2379 get /hanix/v1/assignments/hanix-fixture --print-value-only"
    ).strip()
    assignment_node = lambda: json.loads(assignment())["node_id"]
    owner_record = lambda: controller.succeed(
        "${pkgs.etcd}/bin/etcdctl --endpoints=http://192.0.2.10:2379 get /hanix/v1/owners/hanix-fixture --print-value-only"
    ).strip()
    route_command = "curl -fsS http://127.0.0.1:2019/config/ | jq -r '.apps.http.servers.srv0.routes[] | select(.handle[-1].upstreams != null) | .handle[-1].upstreams[0].dial'"

    def wait_for_route(machine, node):
        machine.wait_until_succeeds(
            f'test "$({route_command})" = {address_for[node]}:8090', timeout=15
        )
    assert assignment_node() == node_name(owner)
    assert json.loads(owner_record())["node_id"] == node_name(owner)
    controller.wait_until_succeeds(
        "${pkgs.etcd}/bin/etcdctl --endpoints=http://192.0.2.10:2379 get /hanix/v1/apps/hanix-fixture/status | grep -q healthy",
        timeout=20,
    )
    for machine in [worker_a, worker_b]:
        wait_for_route(machine, node_name(owner))
    worker_a.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q '192.0.2.20/24'", timeout=20)
    worker_b.succeed("! ip -4 addr show dev eth1 | grep -q '192.0.2.20/24'")
    assert controller.succeed(
        "curl -kfsS --resolve fixture.test:443:192.0.2.20 https://fixture.test/owner"
    ).strip() == node_name(owner)

    failover_started = time.monotonic()
    owner.succeed("systemctl kill --signal=SIGKILL hanix-fixture.service")
    observed_failure_state = None
    for _ in range(40):
        state = controller.succeed(
            "${pkgs.etcd}/bin/etcdctl --endpoints=http://192.0.2.10:2379 get /hanix/v1/apps/hanix-fixture/status --print-value-only | jq -r '.state // empty'"
        ).strip()
        if state and state != "healthy":
            observed_failure_state = state
            break
        time.sleep(0.25)
    assert observed_failure_state in {"unhealthy", "failing_over", "starting", "failed"}
    replacement = wait_for_owner(previous=owner)
    assert replacement is not owner
    assert len(active_workers()) == 1
    assert owner.succeed("systemctl is-active hanix-fixture.service || true").strip() != "active"
    assert assignment_node() == node_name(replacement)
    assert json.loads(owner_record())["node_id"] == node_name(replacement)
    for machine in [worker_a, worker_b]:
        wait_for_route(machine, node_name(replacement))
    assert controller.succeed(
        "curl -kfsS --resolve fixture.test:443:192.0.2.20 https://fixture.test/owner"
    ).strip() == node_name(replacement)
    failover_seconds = time.monotonic() - failover_started
    assert failover_seconds < 60
    print(f"verified owner, route, readiness, and VIP recovery in {failover_seconds:.2f}s")

    replacement.succeed("systemctl restart hanix-agent.service")
    replacement.wait_for_unit("hanix-agent.service", timeout=30)
    owner = wait_for_owner(timeout=60)
    assert len(active_workers()) == 1

    other = worker_b if owner is worker_a else worker_a
    owner.succeed("iptables -I OUTPUT 1 -d 192.0.2.10 -p tcp --dport 2379 -j DROP")
    owner.wait_until_succeeds("! systemctl is-active --quiet hanix-fixture.service", timeout=20)
    time.sleep(12)
    assert not active_workers(), "partitioned owner must not overlap with a replacement"
    assert other.succeed("systemctl is-active hanix-fixture.service || true").strip() != "active"
    owner.succeed("iptables -D OUTPUT -d 192.0.2.10 -p tcp --dport 2379 -j DROP")
    recovered = wait_for_owner(timeout=60)
    assert len(active_workers()) == 1
    assert assignment_node() == node_name(recovered)
    assert json.loads(owner_record())["node_id"] == node_name(recovered)
    recovered.succeed("curl -fsS http://127.0.0.1:${toString port}/ready")
    for machine in [worker_a, worker_b]:
        wait_for_route(machine, node_name(recovered))

    worker_a.succeed("systemctl stop postgresql.service")
    worker_b.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q '192.0.2.20/24'", timeout=15)
    worker_a.succeed("! ip -4 addr show dev eth1 | grep -q '192.0.2.20/24'")
    assert controller.succeed(
        "curl -kfsS --resolve fixture.test:443:192.0.2.20 https://fixture.test/owner"
    ).strip() == node_name(recovered)
    worker_a.succeed("systemctl start postgresql.service")
    worker_a.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q '192.0.2.20/24'", timeout=15)
    worker_b.succeed("! ip -4 addr show dev eth1 | grep -q '192.0.2.20/24'")
    assert controller.succeed(
        "curl -kfsS --resolve fixture.test:443:192.0.2.20 https://fixture.test/owner"
    ).strip() == node_name(recovered)
  '';
}
