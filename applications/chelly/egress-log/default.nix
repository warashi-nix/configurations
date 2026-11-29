# warashi.chelly.egressLog の実装。macOS の専用構成で、Podman machine の外向き通信の
# 宛先を gvproxy に記録させる。
#
# VM の網は vfkit から gvproxy を通って macOS 側の通常のソケットで出るので、記録を
# gvproxy に置けば VM の中から外せない。記録は VM に共有しない ~/Library/Logs に置く。
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.warashi.chelly.egressLog;
  chellyCfg = config.warashi.chelly;
  gvproxy = pkgs.callPackage ./package.nix { inherit (cfg) logPath; };
in
{
  options.warashi.chelly.egressLog = {
    enable = mkEnableOption "Podman machine の外向き通信の宛先の記録";
    logPath = mkOption {
      type = types.str;
      default = "${config.home.homeDirectory}/Library/Logs/chelly-egress.jsonl";
      description = "記録を追記するファイル。VM に共有する領域には置かない。";
    };
  };

  config = mkIf (chellyCfg.enable && cfg.enable) {
    assertions = [
      {
        assertion = pkgs.stdenv.hostPlatform.isDarwin;
        message = "warashi.chelly.egressLog は macOS の chelly 用";
      }
    ];

    warashi.chelly.podmanPackage = pkgs.podman.override { inherit gvproxy; };
  };
}
