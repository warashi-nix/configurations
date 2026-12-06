# warashi.chelly.prepare の実装。chelly run の前に、agent が mount する clone の依存を
# 別のコンテナで用意し、agent には書き足すだけの binary cache を read-only で渡す。
#
# 準備のコンテナには token・claude-state・clone を渡さず、agent が書ける volume も mount しない。
# 承認の置き場所は VM に共有しない state に置き、agent から書き換えられないようにする。
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.warashi.chelly;
  cache = "/home/warashi/.cache/chelly-prepare";
  package = pkgs.callPackage ./package.nix {
    podman = cfg.podmanPackage;
    stateDirectory = "${config.xdg.stateHome}/chelly-prepare";
    inherit (cfg) workspaces;
    additionalMounts = cfg.settings.additional_mounts;
    runArgs = [
      # keep-id は agent と同じ uid で volume に書き、agent から読めるようにするため。
      "--userns=keep-id"
      "--cpus=4"
      "--memory=8G"
      "--memory-swap=8G"
      "--volume=chelly-prepare-nix:/nix"
      "--volume=chelly-prepare-cache:${cache}"
      "--env=CHELLY_PREPARE_CACHE=${cache}"
    ]
    ++ optional (
      cfg.prepare.images != [ ]
    ) "--env=CHELLY_PREPARE_IMAGES=${concatStringsSep " " cfg.prepare.images}"
    # private な Go module は agent と同じく chelly-go-proxy から取り、準備に credential を渡さない。
    ++ filter (
      arg: hasPrefix "--env=GOPROXY=" arg || hasPrefix "--env=GONOSUMDB=" arg
    ) cfg.runtime_options.podman.run;
    # remote.nix が agent に付けるのと同じ理由で、guest の VM では OOM で先に選ばせ、
    # 出力 (採取の tar を含む) を guest のメモリの journald に積まない。
    hostArgs = optionals (cfg.remote.uri != null) [
      "--oom-score-adj=1000"
      "--log-driver=none"
    ];
    npmTokenFile = cfg.prepare.npmRegistry.tokenFile;
    npmHost = cfg.prepare.npmRegistry.host;
    next = getExe' cfg.package "chelly";
  };
in
{
  options.warashi.chelly.prepare = {
    enable = mkEnableOption "依存を別のコンテナで用意してから chelly run を起動する";
    images = mkOption {
      type = types.listOf (types.strMatching "[a-z0-9.-]+(:[0-9]+)?/[^[:space:]]+");
      default = [ ];
      example = [ "docker.io/library/postgres:17" ];
      description = ''
        agent の入れ子の podman で使う image。registry を含む名前で書く。準備が tar に取り、
        agent は ~/.cache/chelly-prepare/images から podman load する。
      '';
    };
    npmRegistry = {
      tokenFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          private な npm registry の token を置いたホスト側のファイル。準備の間だけ VM の中に
          中継を立て、中継が Authorization を足す。準備と agent には token を渡さない。
        '';
      };
      host = mkOption {
        type = types.str;
        default = "npm.pkg.github.com";
        description = "中継する private な npm registry の host。";
      };
    };
    package = mkOption {
      type = types.package;
      readOnly = true;
      internal = true;
      description = "The chelly-prepare entry built from this configuration.";
    };
  };

  config = mkIf (cfg.enable && cfg.prepare.enable) {
    warashi.chelly = {
      prepare.package = package;
      runEntry = getExe package;
      settings.additional_mounts = [ "chelly-prepare-cache:${cache}:ro" ];
      runtime_options.podman.run = [ "--env=CHELLY_PREPARE_CACHE=${cache}" ];
    };
  };
}
