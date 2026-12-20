{ pkgs, cydoTest, mockApiSrc, claude, testsSrc, forceShutdown ? false }:

pkgs.testers.runNixOSTest {
  name = if forceShutdown then "cydo-agy-force-shutdown" else "cydo-agy-pause";

  nodes.machine = {
    boot.kernel.sysctl."vm.panic_on_oom" = pkgs.lib.mkIf (!forceShutdown) 1;
    imports = [ (import ./agent-scope-guest.nix { inherit cydoTest mockApiSrc claude testsSrc; }) ];
    environment.systemPackages = [ pkgs.agy-cli ];
    environment.etc."cydo-vm/agy-pause-client.py".source = ./agy-pause-client.py;
    systemd.user.services.cydo = {
      path = [ pkgs.agy-cli ];
      environment = {
        CYDO_AUTH = "disabled";
        CYDO_LISTEN_ADDRESS = "127.0.0.1";
        ANTIGRAVITY_APP_DATA_DIR = pkgs.lib.mkForce "/home/alice/.agy-probe";
        CLOUD_CODE_URL = pkgs.lib.mkForce "http://127.0.0.1:9000";
        DBUS_SESSION_BUS_ADDRESS = pkgs.lib.mkForce "unix:path=/tmp/agy-no-dbus";
      };
    };
  };

  testScript = builtins.readFile ./agent-scope-common.py + "\n" + ''
    prepare_workspace("""default_agent: agy
    workspaces:
      local:
        root: /home/alice/ws
    """ + ${builtins.toJSON (pkgs.lib.optionalString (!forceShutdown) "    sandbox:\n      limits:\n        memory: {max: 512M}\n        swap: {max: 0}\n")})
    machine.succeed(alice("""mkdir -p ~/.agy-probe
    (umask 077; cat > ~/.agy-probe/antigravity-oauth-token <<'JSON'
    {"auth_method":"consumer","id_token_email":"fixture@example.invalid","token":{"access_token":"fixture","refresh_token":"fixture","token_type":"Bearer","expiry":"2099-01-01T00:00:00Z"}}
    JSON
    )
    """), timeout=HANG_TIMEOUT)
    machine.succeed(ctl("start cydo.service"), timeout=HANG_TIMEOUT)
    machine.wait_for_open_port(3940, timeout=HANG_TIMEOUT)
  '' + (if forceShutdown then builtins.readFile ./agy-force-shutdown.py else ''
    print(value("python3 /etc/cydo-vm/agy-pause-client.py 2>&1"))
    machine.succeed(ctl("stop cydo.service"), timeout=HANG_TIMEOUT)
  '');
}
