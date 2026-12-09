{ pkgs, cydoTest, mockApiSrc, claude, testsSrc }:

pkgs.testers.runNixOSTest {
  name = "cydo-agent-scopes";

  nodes.machine = import ./agent-scope-guest.nix { inherit cydoTest mockApiSrc claude testsSrc; };

  testScript = builtins.readFile ./agent-scope-common.py + "\n" + builtins.readFile ./agent-scopes.py;
}
