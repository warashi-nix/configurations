# macOS の chelly を、本人の環境・権限から分離した専用構成にする。
#
# NixOS (hestia) は別の OS ユーザーを境界にし、modules/nixos/chelly-agent.nix が
# 専用入口 chelly を足す。macOS には別ユーザーも sudo の入口も無いので、
# Podman machine に共有するディレクトリを境界にする。VM に見せるのは専用領域と
# ~/.local/share/chelly の実体だけで、home 全体・本人の ~/.claude・~/.copilot・
# 本人の clone は共有しない。コンテナを抜けて VM に入られても、届くのはその範囲に限る。
#
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.warashi.chelly;
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  dataDir = "${config.xdg.dataHome}/chelly";
  # Mac の /nix は VM に無いので、配布 bundle は git-ignore と同じく実体を置いて渡す。
  agentConfigPath = "${dataDir}/agent-config";
  # extraSettingsSources は秘密情報を含みうるので store の bundle には入れず、実体にだけ重ねる。
  agentClaudeSettings = "${agentConfigPath}/claude/settings.json";
  agentClaudeBase = "${agentConfigPath}/claude/settings.base.json";
  agentClaudeExtra = "${agentConfigPath}/claude/settings.extra.json";
  agentConfig = pkgs.linkFarm "chelly-agent-config" [
    {
      name = "claude";
      path = config.warashi.claude.bundle;
    }
    {
      name = "copilot";
      path = config.warashi.copilot.bundle;
    }
  ];
  handoffSources = mapAttrs (ghq: id: "${cfg.workspaces}/${ghq}/${id}") cfg.handoffRepos;
  mkHandoffSources = "${pkgs.coreutils}/bin/mkdir -p -- ${
    escapeShellArgs ([ cfg.workspaces ] ++ attrValues handoffSources)
  }";
  sessionMessaging = pkgs.callPackage ./session-messaging.nix { };
  buildHooks = import ./build-hooks.nix { inherit lib; };
  # --handoff NAME で同じ名前の clone を集める。共有範囲は専用領域だけなので、走査もその中に閉じる。
  handoffSession = pkgs.callPackage ./handoff-session/package.nix {
    inherit (cfg) workspaces;
    chelly = cfg.package;
    additionalMounts = cfg.settings.additional_mounts;
    fixedSources = attrValues handoffSources;
    sessionDirectory = handoffSources.${cfg.handoffSessionRepo};
  };
  # handoff clone の mount 元は NixOS の runner と同じく起動のたびに用意する。podman は
  # bind mount の元を作らず、chelly-handoff remove が clone とその親を消すため。
  script = pkgs.writeShellScriptBin "chelly" ''
    ${mkHandoffSources}
    # 補完のたびに Podman machine へ問い合わせない。
    case "''${1:-}" in
      __complete | __completeNoDesc) ;;
      *) ${getExe sessionMessaging.anchor} ;;
    esac
    ${buildHooks.wrap cfg.buildHooks (getExe handoffSession)}
  '';
  completions = pkgs.callPackage ./completions.nix { chelly = cfg.package; };
  wrapper = pkgs.symlinkJoin {
    name = "chelly-wrapper";
    paths = [
      script
      completions
    ];
    passthru = { inherit script completions; };
  };
in
{
  options.warashi.chelly = {
    workspaces = mkOption {
      type = types.str;
      default =
        if isDarwin then "${config.home.homeDirectory}/chelly-workspaces" else "/srv/chelly-workspaces";
      description = ''
        chelly-handoff が専用 clone を置く領域。
        NixOS では chelly-agent runner の作業領域、macOS では Podman machine に共有する
        ディレクトリと一致させる。
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = isDarwin;
        message = "warashi.chelly は macOS 用。NixOS では warashi.chelly-agent を使う";
      }
    ];

    sops.secrets.chelly-agent-dotenv = { };

    warashi.chelly = {
      settings.additional_mounts = [
        # keep-sorted start
        # bundle は CHELLY_AGENT_CONFIG と同じ path で見せる。NixOS 版は /nix の mount 越しに
        # store path が届くが、Mac では実体を bind mount しないと entrypoint が黙って何も写さない。
        "${agentConfigPath}:${agentConfigPath}:ro"
        "claude-state:/home/warashi/.claude"
        "copilot-state:/home/warashi/.copilot"
        # keep-sorted end
      ]
      ++ mapAttrsToList (ghq: source: "${source}:/home/warashi/ghq/${ghq}") handoffSources;
      runtime_options.podman.run = [
        "--env=CHELLY_AGENT_CONFIG=${agentConfigPath}"
        "--env=CLAUDE_CONFIG_DIR=/home/warashi/.claude"
        "--env=IS_DEMO=1"
      ]
      ++ sessionMessaging.runArgs;
      settings.init = sessionMessaging.settings.init;
    };

    home.packages = [ wrapper ];

    # machine は home-manager の activation が、無いときだけ宣言どおりに init する。
    # 既存 machine の volumes は変えられないので、共有範囲を変えるときは本人が
    # podman machine rm を実行してから switch する。
    services.podman = {
      enable = true;
      package = cfg.podmanPackage;
      # 既定 machine は /Users を丸ごと共有するので、境界に反する。
      useDefaultMachine = false;
      # provider を containers.conf に書き、CONTAINERS_MACHINE_PROVIDER の export を不要にする。
      settings.containers.machine.provider = "applehv";
      machines.chelly = {
        cpus = 4;
        memory = 8192;
        rootful = false;
        volumes = [
          "${cfg.workspaces}:${cfg.workspaces}"
          "${dataDir}:${dataDir}"
        ];
        # watchdog は stop しても起動し直すので、起動・停止は本人の操作に残す。
        autoStart = false;
      };
    };

    home.activation = {
      # linkFarm は store への symlink なので、VM から解決できるよう実体に展開する。
      # store の read-only mode を引き継ぐと次回の上書きで失敗するので mode は付け直す。
      # machine の init より前に mount 元を用意する。VM 起動時に無い source は共有できない。
      chelly-agent-config = hm.dag.entryBetween [ "podmanMachines" ] [ "writeBoundary" ] ''
        run ${pkgs.coreutils}/bin/rm -rf ${escapeShellArg agentConfigPath}
        run ${pkgs.coreutils}/bin/mkdir -p ${escapeShellArg dataDir}
        run ${pkgs.coreutils}/bin/cp -RL --no-preserve=mode ${agentConfig} ${escapeShellArg agentConfigPath}
        ${optionalString (config.warashi.claude.extraSettingsSources != [ ]) ''
          # リダイレクトで新しく作るファイルは umask の mode になるので、書き込み先は 0600 で先に作る。
          run ${pkgs.coreutils}/bin/mv ${escapeShellArg agentClaudeSettings} ${escapeShellArg agentClaudeBase}
          run ${pkgs.coreutils}/bin/install -m 0600 /dev/null ${escapeShellArg agentClaudeExtra}
          run ${pkgs.coreutils}/bin/install -m 0600 /dev/null ${escapeShellArg agentClaudeSettings}
          run ${getExe config.warashi.claude.extraSettings} > ${escapeShellArg agentClaudeExtra}
          run ${getExe pkgs.jq} -s '.[0] * .[1]' ${escapeShellArg agentClaudeBase} ${escapeShellArg agentClaudeExtra} \
            > ${escapeShellArg agentClaudeSettings}
          run ${pkgs.coreutils}/bin/rm -f ${escapeShellArg agentClaudeBase} ${escapeShellArg agentClaudeExtra}
        ''}
      '';
      # podman machine は VM 起動時に無い source を共有できず、podman は bind mount の元を
      # 作らない。handoff clone が無くても起動できるよう、専用領域と mount 元を先に用意する。
      chelly-workspaces = hm.dag.entryBetween [ "podmanMachines" ] [ "writeBoundary" ] ''
        run ${mkHandoffSources}
      '';
    };
  };
}
