{
  lib,
  runCommand,
  athenaPkgs,
  homeManagerLib,
  chellyModuleInputs,
}:
let
  chellyHomeConfig = import ../test-home.nix { inherit homeManagerLib chellyModuleInputs; };

  mac = chellyHomeConfig {
    pkgs = athenaPkgs;
    hostHomeModule = ../../../hosts/athena/homes/chelly.nix;
  };
  macWithoutLog = chellyHomeConfig {
    pkgs = athenaPkgs;
    hostHomeModule = ../../../hosts/athena/homes/chelly.nix;
    extraModules = [ { warashi.chelly.egressLog.enable = lib.mkForce false; } ];
  };

  logPath = mac.warashi.chelly.egressLog.logPath;
  podmans = config: {
    path = (lib.findFirst (p: (p.pname or "") == "podman") null config.home.packages).drvPath;
    machine = config.services.podman.package.drvPath;
  };
  loggingPodman =
    (athenaPkgs.podman.override {
      gvproxy = athenaPkgs.callPackage ./package.nix { inherit logPath; };
    }).drvPath;

  tests = lib.runTests {
    # PATH の podman と machine を起動する podman が違うと、PATH から起動した machine は
    # 記録の無い gvproxy を使う。
    test-athena-starts-machines-with-logging-gvproxy = {
      expr = podmans mac;
      expected = {
        path = loggingPodman;
        machine = loggingPodman;
      };
    };
    # VM に共有する領域に置くと、agent が記録を書き換えられる。
    test-log-stays-outside-vm-shares = {
      expr = {
        inherit logPath;
        shared = lib.any (
          volume: lib.hasPrefix (lib.head (lib.splitString ":" volume)) logPath
        ) mac.services.podman.machines.chelly.volumes;
      };
      expected = {
        logPath = "/Users/warashi/Library/Logs/chelly-egress.jsonl";
        shared = false;
      };
    };
    test-nothing-changes-without-log = {
      expr = podmans macWithoutLog;
      expected = {
        path = athenaPkgs.podman.drvPath;
        machine = athenaPkgs.podman.drvPath;
      };
    };
  };
in
assert lib.assertMsg (tests == [ ]) (builtins.toJSON tests);
runCommand "chelly-egress-log-config-check" { } ''
  mkdir "$out"
''
