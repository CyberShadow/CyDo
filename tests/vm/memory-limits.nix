{ pkgs, cydoTest, mockApiSrc, claude, testsSrc }:

pkgs.testers.runNixOSTest {
  name = "cydo-memory-limits";

  nodes.machine = {
    imports = [ (import ./agent-scope-guest.nix { inherit cydoTest mockApiSrc claude testsSrc; }) ];
    # The NixOS test default of 2 panics on a cgroup OOM.
    boot.kernel.sysctl."vm.panic_on_oom" = 1;
    systemd.oomd = {
      enable = true;
      enableRootSlice = false;
      enableSystemSlice = false;
      enableUserSlices = false;
      settings.OOM.DefaultMemoryPressureDurationSec = "1s";
    };
    environment.etc."cydo-vm/memory-churn.py".text = ''
      data = bytearray(500 * 1024**2)
      while True:
          for i in range(0, len(data), 4096):
              data[i] ^= 1
          churn = bytearray(20 * 1024**2)
          del churn
    '';
  };

  testScript = builtins.readFile ./agent-scope-common.py + "\n" + builtins.readFile ./memory-limits.py;
}
