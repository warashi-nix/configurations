{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.warashi.chelly-agent;
  buildHooks = import ../../applications/chelly/build-hooks.nix { inherit lib; };
  username = "chelly-agent";
  home = "/var/lib/chelly-agent";
  workspaces = "/srv/chelly-workspaces";
  # 作業領域の既存ファイルが持つ gid と同じ値。変えると既存 clone のグループが外れる。
  workspacesGid = 988;
  owner = config.warashi.username;
  ownerHome = config.users.users.${owner}.home;
  homeConfig = config.home-manager.users.${owner};
  # macOS と同じ handoff clone を同じ path に見せる。定義は applications/chelly/handoff-repos.nix。
  handoffRepos = homeConfig.warashi.chelly.handoffRepos;
  handoffSources = lib.mapAttrs (ghq: id: "${workspaces}/${ghq}/${id}") handoffRepos;
  # image 内のユーザー。既存の named volume の中身はこの所有で作られている。
  containerUid = 1000;
  containerGid = 100;
  chelly = inputs.chelly.packages.${pkgs.stdenv.hostPlatform.system}.chelly;
  proxy = config.warashi.chelly-nix-proxy;
  sessionMessaging = pkgs.callPackage ../../applications/chelly/session-messaging.nix { };
  # 本人の home-manager が host の ~/.claude と ~/.copilot に書くものと同じ生成物。
  # /nix は read-only で mount 済みなので store path をそのまま渡し、image の
  # entrypoint が volume へ写す。本人の実 home や認証状態は含まれない。
  agentConfig = pkgs.linkFarm "chelly-agent-config" [
    {
      name = "claude";
      path = homeConfig.warashi.claude.bundle;
    }
    {
      name = "copilot";
      path = homeConfig.warashi.copilot.bundle;
    }
  ];
  agentGroups = [
    config.users.users.${username}.group
  ]
  ++ config.users.users.${username}.extraGroups
  ++ lib.attrNames (lib.filterAttrs (_: group: lib.elem username group.members) config.users.groups);
  tomlFormat = pkgs.formats.toml { };
  additionalMounts = [
    "/nix:/nix:ro"
    "${proxy.socketDir}:/nix/var/nix/daemon-socket:ro"
    "${homeConfig.xdg.configFile."git/ignore".source}:/home/warashi/.config/git/ignore:ro"
    "claude-state:/home/warashi/.claude"
    "copilot-state:/home/warashi/.copilot"
    "go-cache:/home/warashi/.cache/go-build"
    "go-mod:/home/warashi/go/pkg/mod"
    "nix-cache:/home/warashi/.cache/nix"
  ]
  ++ lib.mapAttrsToList (ghq: source: "${source}:/home/warashi/ghq/${ghq}") handoffSources;
  # --handoff NAME で同じ名前の clone を集める。名前の解決と走査は専用ユーザーのまま行う。
  handoffSession = pkgs.callPackage ../../applications/chelly/handoff-session/package.nix {
    inherit chelly workspaces additionalMounts;
    fixedSources = lib.attrValues handoffSources;
    sessionDirectory = handoffSources.${homeConfig.warashi.chelly.handoffSessionRepo};
  };
  configFile = tomlFormat.generate "chelly-agent.toml" {
    container_cmd = lib.getExe pkgs.podman;
    additional_mounts = additionalMounts;
    inherit (sessionMessaging.settings) init;
    env_files = cfg.envfiles;
    inherit_env = [
      "COLORTERM"
      "TERM"
      "TERM_PROGRAM"
      "TERM_PROGRAM_VERSION"
    ];
    runtime_options = [
      {
        runtime = "podman";
        subcommand = "build";
        args = [
          "--build-arg=UID=${toString containerUid}"
          "--build-arg=GID=${toString containerGid}"
        ];
      }
      {
        runtime = "podman";
        subcommand = "run";
        args =
          import ../../applications/chelly/podman-run-args.nix
          ++ cfg.runArgs
          ++ sessionMessaging.runArgs
          ++ [
            # コンテナには ~/.nix-profile が無く、ホストの nix は /run/current-system 経由でしか
            # 見えないため、daemon と同じ版の nix を store path で直接渡して entrypoint が PATH に足す。
            "--env=CHELLY_NIX_BIN=${config.nix.package}/bin"
            "--env=CHELLY_AGENT_CONFIG=${agentConfig}"
            "--env=CLAUDE_CONFIG_DIR=/home/warashi/.claude"
            "--env=IS_DEMO=1"
            # 既定の journald ドライバは agent の出力を丸ごとホストの journal に書き、NVMe の書き込みを増やす。
            # 会話は claude-state に残るので journal の写しは使わない。attach は log driver に依らず通る。
            "--log-driver=none"
            # 作業 clone は親の setgid で chelly-workspaces を持つ。コンテナ内で対応させて
            # 所属させないと、nixfmt などが書き戻しでグループを付け直せない。
            # --gidmap は --userns と併用できないので、keep-id 相当も + 記法の対応表で書く。
            "--uidmap=+u${toString containerUid}:0:1"
            "--gidmap=+g${toString containerGid}:0:1"
            "--gidmap=+g${toString workspacesGid}:@${toString workspacesGid}"
            "--group-add=${toString workspacesGid}"
          ];
      }
    ];
  };
  runner = pkgs.writeShellApplication {
    name = "chelly-agent-runner";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      if [[ "$(id -un)" != ${lib.escapeShellArg username} ]]; then
        echo "chelly-agent: run through the chelly launcher" >&2
        exit 1
      fi
      if [[ -r ${lib.escapeShellArg ownerHome} || -x ${lib.escapeShellArg ownerHome} ]]; then
        echo "chelly-agent: the primary user's home must not be accessible to the agent account" >&2
        exit 1
      fi
      case "$(pwd -P)" in
        ${workspaces}|${workspaces}/*) ;;
        *)
          echo "chelly-agent: start inside ${workspaces}, using an independent clone" >&2
          exit 1
          ;;
      esac
      # podman は bind mount の元を作らず statfs で落ちる。clone を remove した後も
      # 起動できるよう、ここで毎回用意する。mode は chelly-handoff create と同じ umask で、
      # 親の setgid で chelly-workspaces から閲覧できる。
      ${lib.optionalString (
        handoffSources != { }
      ) "(umask 0027 && mkdir -p -- ${lib.escapeShellArgs (lib.attrValues handoffSources)})"}
      runtime_dir="/run/user/$(id -u)"
      if [[ ! -d "$runtime_dir" ]]; then
        echo "chelly-agent: user runtime directory is missing; check the lingering user manager" >&2
        exit 1
      fi
      agent_env=(
        HOME=${lib.escapeShellArg home}
        USER=${lib.escapeShellArg username}
        LOGNAME=${lib.escapeShellArg username}
        XDG_CONFIG_HOME=/etc/chelly-agent
        XDG_DATA_HOME=${lib.escapeShellArg "${home}/.local/share"}
        XDG_CACHE_HOME=${lib.escapeShellArg "${home}/.cache"}
        XDG_RUNTIME_DIR="$runtime_dir"
        DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime_dir/bus"
        PATH=${lib.escapeShellArg "${config.security.wrapperDir}:${
          lib.makeBinPath [
            pkgs.podman
            pkgs.gitMinimal
            pkgs.coreutils
            pkgs.util-linux
          ]
        }"}
        LANG=C.UTF-8
        TERM="''${TERM:-dumb}"
        COLORTERM="''${COLORTERM:-}"
        TERM_PROGRAM="''${TERM_PROGRAM:-}"
        TERM_PROGRAM_VERSION="''${TERM_PROGRAM_VERSION:-}"
      )
      # anchor は chelly が使うのと同じ podman の storage に作る。
      env -i "''${agent_env[@]}" ${lib.getExe sessionMessaging.anchor}
      exec env -i "''${agent_env[@]}" ${lib.getExe handoffSession} "$@"
    '';
  };
  launcherScript = pkgs.writeShellScriptBin "chelly" ''
    # 補完はコマンド一覧と、本人も読める専用領域の handoff 名を返すだけなので、本人のまま答えさせる。
    # runner は作業領域の外での起動を拒むので、通すと領域外では補完が効かない。
    case "''${1:-}" in
      __complete | __completeNoDesc) exec ${lib.getExe handoffSession} "$@" ;;
      # 横断セッションは handoff-session が brainium に移って起動する。本人の home などから
      # 打っても runner の cwd の判定を通るよう、先に領域に入る。
      --handoff) cd -- ${workspaces} ;;
    esac
    ${buildHooks.wrap cfg.buildHooks "${config.security.wrapperDir}/sudo -n -H -u ${username} -- ${lib.getExe runner}"}
  '';
  launcher = pkgs.symlinkJoin {
    name = "chelly";
    paths = [
      launcherScript
      (pkgs.callPackage ../../applications/chelly/completions.nix { inherit chelly; })
    ];
  };
in
{
  options.warashi.chelly-agent = {
    enable = lib.mkEnableOption "dedicated rootless chelly account";
    envfiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Dedicated runtime envfiles readable by chelly-agent. Use decrypted secret paths,
        not Nix store files or the primary user's authentication state.
        No model credentials are supplied by default.
      '';
    };
    buildHooks = buildHooks.option;
    runArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra podman run arguments for agent containers.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion =
          !(lib.any (
            user: user == username || user == "*" || lib.any (group: user == "@${group}") agentGroups
          ) config.nix.settings.trusted-users);
        message = "chelly-agent must not be a trusted Nix user or belong to a trusted Nix group";
      }
      {
        assertion = proxy.enable;
        message = "chelly-agent requires the untrusted Nix proxy";
      }
      {
        assertion = lib.elem config.users.users.${owner}.homeMode [
          "700"
          "0700"
        ];
        message = "chelly-agent requires the primary user's homeMode to be 700";
      }
      {
        assertion = lib.all (
          path: lib.hasPrefix "/" path && !(lib.hasPrefix "${builtins.storeDir}/" path)
        ) cfg.envfiles;
        message = "chelly-agent envfiles must be absolute runtime paths outside the Nix store";
      }
    ];

    users.users.${username} = {
      isSystemUser = true;
      group = username;
      extraGroups = [ "chelly-workspaces" ];
      inherit home;
      homeMode = "700";
      createHome = true;
      linger = true;
      shell = pkgs.bashInteractive;
      autoSubUidGidRange = false;
      subUidRanges = [
        {
          startUid = 300000;
          count = 196608;
        }
      ];
      subGidRanges = [
        {
          startGid = 300000;
          count = 196608;
        }
        {
          startGid = workspacesGid;
          count = 1;
        }
      ];
    };
    users.groups.${username} = { };
    users.groups.chelly-workspaces.gid = workspacesGid;
    users.users.${owner}.extraGroups = [ "chelly-workspaces" ];
    systemd.tmpfiles.rules = [
      "d ${workspaces} 2750 ${username} chelly-workspaces - -"
    ];

    warashi.chelly-nix-proxy.socketGroup = username;
    environment.etc = {
      "chelly-agent/chelly/config.toml".source = configFile;
      "chelly-agent/chelly/Dockerfile".source = ../../applications/chelly/Dockerfile;
    };
    environment.systemPackages = [ launcher ];
    security.sudo.extraRules = [
      {
        users = [ owner ];
        runAs = username;
        commands = [
          {
            command = lib.getExe runner;
            options = [
              "NOPASSWD"
              "NOSETENV"
            ];
          }
        ];
      }
    ];
  };
}
