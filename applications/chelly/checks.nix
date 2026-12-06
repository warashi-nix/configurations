{
  lib,
  runCommand,
  bash,
  coreutils,
  gawk,
  git,
  jq,
  nix,
  athena,
  hestia,
  athenaPkgs,
  hestiaPkgs,
  homeManagerLib,
  chellyModuleInputs,
  stdenv,
}:
let
  macHome = athena.home-manager.users.warashi;
  linuxHome = hestia.home-manager.users.warashi;

  # macHome.home.packages / linuxHome.home.packages は完全な host config が持ち込む
  # 無関係なパッケージまで含むので、Podman の有無だけを見るテストは最小構成で評価する。
  chellyHomeConfig = import ./test-home.nix { inherit homeManagerLib chellyModuleInputs; };

  installsPackage =
    pname: home: lib.any (package: (package.pname or package.name or "") == pname) home.home.packages;
  installsPodman = installsPackage "podman";
  macRunArgs = macHome.warashi.chelly.runtime_options.podman.run;
  macMounts = macHome.warashi.chelly.settings.additional_mounts;
  macWorkspaces = "${macHome.home.homeDirectory}/chelly-workspaces";

  darwinChellyHome = chellyHomeConfig {
    pkgs = athenaPkgs;
    hostHomeModule = ../../hosts/athena/homes/chelly.nix;
  };
  darwinChellyHomeWithExtraSettings = chellyHomeConfig {
    pkgs = athenaPkgs;
    hostHomeModule = ../../hosts/athena/homes/chelly.nix;
    extraModules = [
      { warashi.claude.extraSettingsSources = [ { path = "/managed-settings.json"; } ]; }
    ];
  };
  linuxChellyHome = chellyHomeConfig {
    pkgs = hestiaPkgs;
    hostHomeModule = { };
  };
  vmUri = "ssh://warashi@10.231.0.2/run/user/1000/podman/podman.sock";
  vmIdentity = "/home/warashi/.ssh/chelly-vm";
  linuxRemoteChellyHome = chellyHomeConfig {
    pkgs = hestiaPkgs;
    hostHomeModule = {
      warashi.chelly = {
        enable = true;
        uid = 1000;
        gid = 100;
        remote = {
          uri = vmUri;
          identity = vmIdentity;
        };
      };
    };
  };
  findWrapper =
    home: lib.findFirst (package: (package.name or "") == "chelly-wrapper") null home.home.packages;
  # home-manager の config は assertion が落ちていると読んだ時点で throw する。
  evaluates = home: (builtins.tryEval home.warashi.chelly.enable).success;

  tests = lib.runTests {
    test-mac-selects-podman = {
      expr = macHome.warashi.chelly.settings.container_cmd or null;
      expected = "podman";
    };
    test-darwin-installs-podman-with-nix = {
      expr = installsPodman darwinChellyHome;
      expected = true;
    };
    # Linux では chelly VM を持つホストだけが chelly を有効にする。
    test-linux-home-has-no-chelly-by-default = {
      expr = {
        package = installsPackage "chelly" linuxChellyHome;
        podman = installsPodman linuxChellyHome;
        config = linuxChellyHome.xdg.configFile ? "chelly/config.toml";
      };
      expected = {
        package = false;
        podman = false;
        config = false;
      };
    };
    # hestia の本人の専用入口は、handoff で作った鍵で chelly VM の podman に入り、
    # guest の本人と同じ uid の image で agent を動かす。
    test-hestia-runs-chelly-in-vm = {
      expr = {
        exports = lib.filter (lib.hasPrefix "export CONTAINER_") (
          lib.splitString "\n" (findWrapper linuxHome).script.text
        );
        build = lib.filter (lib.hasPrefix "--build-arg=") linuxHome.warashi.chelly.runtime_options.podman.build;
      };
      expected = {
        exports = [
          "export CONTAINER_HOST=${lib.escapeShellArg vmUri}"
          "export CONTAINER_SSHKEY=${lib.escapeShellArg vmIdentity}"
        ];
        build = [
          "--build-arg=UID=1000"
          "--build-arg=GID=100"
        ];
      };
    };
    test-mac-does-not-install-podman-with-homebrew = {
      expr = lib.elem "podman" (map (brew: brew.name) athena.homebrew.brews);
      expected = false;
    };
    test-mac-shares-all-caches = {
      expr = lib.all (mount: lib.elem mount macHome.warashi.chelly.settings.additional_mounts) [
        "chelly-nix:/nix"
        "go-cache:/home/warashi/.cache/go-build"
        "go-mod:/home/warashi/go/pkg/mod"
        "nix-cache:/home/warashi/.cache/nix"
      ];
      expected = true;
    };
    test-mac-mounts-materialized-git-ignore = {
      expr = lib.filter (
        mount: lib.hasSuffix ":/home/warashi/.config/git/ignore" mount
      ) macHome.warashi.chelly.settings.additional_mounts;
      expected = [ "${macHome.xdg.dataHome}/chelly/git-ignore:/home/warashi/.config/git/ignore" ];
    };
    test-mac-copies-git-ignore-on-activation = {
      expr = macHome.home.activation ? chelly-git-ignore;
      expected = true;
    };
    test-mac-installs-read-only-git-ignore = {
      expr = lib.hasInfix "/bin/install -D -m 0444" macHome.home.activation.chelly-git-ignore.data;
      expected = true;
    };
    test-remote-build-uses-dockerfile-source = {
      expr = lib.elem "--file=${macHome.warashi.chelly.dockerfile}" macHome.warashi.chelly.runtime_options.podman.build;
      expected = true;
    };
    # macOS は VM の共有範囲を境界にするので、chelly 自体が専用構成になる。
    # 本人の home の状態は mount せず、専用領域と ~/.local/share/chelly の実体だけを使う。
    test-mac-dedicated-does-not-mount-owner-state = {
      expr = lib.filter (
        mount:
        lib.any (prefix: lib.hasPrefix "${macHome.home.homeDirectory}/${prefix}" mount) [
          ".claude"
          ".copilot"
          "ghq"
        ]
      ) macMounts;
      expected = [ ];
    };
    test-mac-dedicated-keeps-agent-state-in-volumes = {
      expr = lib.elem "claude-state:/home/warashi/.claude" macMounts;
      expected = true;
    };
    # chelly では Copilot CLI を使わないので、その状態の volume も置かない。
    test-mac-dedicated-has-no-copilot-state = {
      expr = lib.filter (lib.hasInfix "copilot") macMounts;
      expected = [ ];
    };
    # handoff clone 単体だけを ghq の path に見せる。ghq の親を mount すると、
    # コンテナ内で ghq get した clone が handoff の管理外のまま専用領域に残る。
    test-mac-dedicated-mounts-only-handoff-clones-under-ghq = {
      expr = lib.filter (lib.hasInfix ":/home/warashi/ghq/") macMounts;
      expected = [
        "${macWorkspaces}/github.com/Warashi/brainium/brainium:/home/warashi/ghq/github.com/Warashi/brainium"
      ];
    };
    test-mac-dedicated-merges-downstream-handoff-repos = {
      expr =
        let
          home = chellyHomeConfig {
            pkgs = athenaPkgs;
            hostHomeModule = ../../hosts/athena/homes/chelly.nix;
            extraModules = [ { warashi.chelly.handoffRepos."github.com/acme/pkm" = "main"; } ];
          };
        in
        lib.filter (lib.hasInfix ":/home/warashi/ghq/") home.warashi.chelly.settings.additional_mounts;
      expected = [
        "${macWorkspaces}/github.com/Warashi/brainium/brainium:/home/warashi/ghq/github.com/Warashi/brainium"
        "${macWorkspaces}/github.com/acme/pkm/main:/home/warashi/ghq/github.com/acme/pkm"
      ];
    };
    test-mac-dedicated-mount-sources-stay-in-shared-paths = {
      expr = lib.filter (
        mount:
        lib.hasPrefix "/" mount
        && !(lib.any (prefix: lib.hasPrefix prefix mount) [
          "${macWorkspaces}/"
          "${macHome.xdg.dataHome}/chelly/"
        ])
      ) macMounts;
      expected = [ ];
    };
    test-mac-dedicated-applies-bundle-and-skips-onboarding = {
      expr = {
        bundle = lib.filter (lib.hasPrefix "--env=CHELLY_AGENT_CONFIG=") macRunArgs;
        configDir = lib.elem "--env=CLAUDE_CONFIG_DIR=/home/warashi/.claude" macRunArgs;
        skipsOnboarding = lib.elem "--env=IS_DEMO=1" macRunArgs;
        userns = lib.filter (lib.hasPrefix "--userns=") macRunArgs;
      };
      expected = {
        bundle = [ "--env=CHELLY_AGENT_CONFIG=${macHome.xdg.dataHome}/chelly/agent-config" ];
        configDir = true;
        skipsOnboarding = true;
        userns = [ "--userns=keep-id" ];
      };
    };
    # Mac の /nix は VM に無いので、CHELLY_AGENT_CONFIG の path はそのまま
    # bind mount で見せないと entrypoint が黙って何も写さない。
    test-mac-dedicated-mounts-bundle-at-env-path = {
      expr =
        let
          bundle = lib.removePrefix "--env=CHELLY_AGENT_CONFIG=" (
            lib.findFirst (lib.hasPrefix "--env=CHELLY_AGENT_CONFIG=") "" macRunArgs
          );
        in
        lib.filter (mount: lib.hasPrefix "${bundle}:${bundle}" mount) macMounts;
      expected = [
        "${macHome.xdg.dataHome}/chelly/agent-config:${macHome.xdg.dataHome}/chelly/agent-config:ro"
      ];
    };
    test-mac-dedicated-uses-only-agent-token = {
      expr = {
        envFiles = macHome.warashi.chelly.settings.env_files;
        ownerSecret = macHome.sops.secrets ? chelly-dotenv;
      };
      expected = {
        envFiles = [ macHome.sops.secrets.chelly-agent-dotenv.path ];
        ownerSecret = false;
      };
    };
    test-mac-dedicated-materializes-bundle-and-workspaces = {
      expr = {
        bundle = lib.hasInfix "${macHome.xdg.dataHome}/chelly/agent-config" macHome.home.activation.chelly-agent-config.data;
        workspaces = lib.hasInfix "${macWorkspaces}/github.com/Warashi/brainium/brainium" macHome.home.activation.chelly-workspaces.data;
      };
      expected = {
        bundle = true;
        workspaces = true;
      };
    };
    # 秘密情報を含む extraSettingsSources は store の bundle に入れず、activation で
    # 実体の settings.json にだけ重ね、本人以外に読ませない。
    test-mac-dedicated-merges-extra-settings-on-activation = {
      expr =
        let
          inherit (darwinChellyHomeWithExtraSettings) warashi home;
          data = home.activation.chelly-agent-config.data;
          settings = "${home.homeDirectory}/.local/share/chelly/agent-config/claude/settings.json";
        in
        {
          runsScript = lib.hasInfix (builtins.unsafeDiscardStringContext (lib.getExe warashi.claude.extraSettings)) data;
          restricts = lib.hasInfix "install -m 0600 /dev/null ${settings}" data;
          withoutSources = lib.hasInfix "claude-extra-settings" darwinChellyHome.home.activation.chelly-agent-config.data;
        };
      expected = {
        runsScript = true;
        restricts = true;
        withoutSources = false;
      };
    };
    # 本体の chelly を入れると wrapper と bin/chelly がぶつかるので、wrapper だけを入れる。
    test-mac-dedicated-installs-chelly-wrapper = {
      expr = {
        wrapper = installsPackage "chelly-wrapper" darwinChellyHome;
        upstream = lib.any (package: (package.pname or "") == "chelly") darwinChellyHome.home.packages;
        chellyAgent = installsPackage "chelly-agent" darwinChellyHome;
        workspaces = darwinChellyHome.warashi.chelly.workspaces;
      };
      expected = {
        wrapper = true;
        upstream = false;
        chellyAgent = false;
        workspaces = "/Users/warashi/chelly-workspaces";
      };
    };
    # machine は home-manager の services.podman が宣言どおりに init する。home 全体を共有する
    # 既定 machine と、停止しても起動し直す watchdog は境界と運用に反するので無効。
    test-mac-dedicated-declares-machine-with-shared-paths-only = {
      expr = {
        enabled = macHome.services.podman.enable;
        defaultMachine = macHome.services.podman.useDefaultMachine;
        provider = macHome.services.podman.settings.containers.machine.provider or null;
        machines = lib.mapAttrs (_: machine: {
          inherit (machine)
            autoStart
            cpus
            memory
            rootful
            volumes
            ;
        }) macHome.services.podman.machines;
      };
      expected = {
        enabled = true;
        defaultMachine = false;
        provider = "applehv";
        machines.chelly = {
          autoStart = false;
          cpus = 4;
          memory = 8192;
          rootful = false;
          volumes = [
            "${macWorkspaces}:${macWorkspaces}"
            "${macHome.xdg.dataHome}/chelly:${macHome.xdg.dataHome}/chelly"
          ];
        };
      };
    };
    # chelly-handoff remove は clone とその親を消すので、NixOS の runner と同じく
    # wrapper が起動のたびに用意しないと次の switch まで起動できなくなる。
    test-mac-dedicated-wrapper-recreates-handoff-mount-sources = {
      expr =
        let
          wrapper = lib.findFirst (
            package: (package.name or "") == "chelly-wrapper"
          ) null darwinChellyHome.home.packages;
        in
        wrapper != null
        && lib.hasInfix "mkdir -p -- /Users/warashi/chelly-workspaces /Users/warashi/chelly-workspaces/github.com/Warashi/brainium/brainium" wrapper.script.text;
      expected = true;
    };
    # --profile NAME で agent の profile を選び、--handoff NAME で同じ名前の clone を集めるため、
    # 本体は profile の入口から handoff-session を経て起動する。
    test-mac-dedicated-wrapper-starts-through-profile-and-handoff-session = {
      expr =
        let
          wrapper = lib.findFirst (
            package: (package.name or "") == "chelly-wrapper"
          ) null darwinChellyHome.home.packages;
          inherit (wrapper) profile;
        in
        lib.hasInfix (builtins.unsafeDiscardStringContext "exec ${lib.getExe profile} \"$@\"") wrapper.script.text
        && lib.hasInfix "/bin/chelly-handoff-session" profile.installPhase
        && lib.hasInfix "/agent-config/managed-settings/web.json" profile.installPhase;
      expected = true;
    };
    test-dedicated-starts-chelly-without-preparation-by-default = {
      expr = {
        entry = lib.hasSuffix "/bin/chelly" linuxRemoteChellyHome.warashi.chelly.runEntry;
        cache = lib.filter (lib.hasInfix "chelly-prepare") linuxRemoteChellyHome.warashi.chelly.settings.additional_mounts;
      };
      expected = {
        entry = true;
        cache = [ ];
      };
    };
    test-athena-and-hestia-prepare-before-chelly = {
      expr = map (home: home.warashi.chelly.runEntry == lib.getExe home.warashi.chelly.prepare.package) [
        macHome
        linuxHome
      ];
      expected = [
        true
        true
      ];
    };
    # 準備は handoff clone を集めた後、本体の直前に挟み、agent には準備の cache だけを read-only で見せる。
    # 承認は VM に共有しない state に置く。
    test-mac-dedicated-prepares-before-chelly-when-enabled = {
      expr =
        let
          home = chellyHomeConfig {
            pkgs = athenaPkgs;
            hostHomeModule = ../../hosts/athena/homes/chelly.nix;
            extraModules = [ { warashi.chelly.prepare.enable = true; } ];
          };
          inherit (home.warashi.chelly) runEntry settings runtime_options;
          inherit (home.warashi.chelly.prepare) package;
          installs = text: lib.hasInfix text package.installPhase;
        in
        {
          entry = runEntry == lib.getExe package;
          cache = lib.filter (lib.hasInfix "chelly-prepare") settings.additional_mounts;
          env = lib.filter (lib.hasPrefix "--env=CHELLY_PREPARE_") runtime_options.podman.run;
          state = installs "CHELLY_PREPARE_STATE ${home.xdg.stateHome}/chelly-prepare";
          sharedState = lib.hasPrefix "${home.xdg.dataHome}/chelly" "${home.xdg.stateHome}/chelly-prepare";
          next = installs "CHELLY_PREPARE_NEXT ${builtins.unsafeDiscardStringContext (lib.getExe' home.warashi.chelly.package "chelly")}";
          agentState = lib.filter (
            arg:
            lib.hasInfix "claude-state" arg || lib.hasPrefix "--env-file" arg || lib.hasInfix "workspaces" arg
          ) package.runArgs;
        };
      expected = {
        entry = true;
        cache = [ "chelly-prepare-cache:/home/warashi/.cache/chelly-prepare:ro" ];
        env = [ "--env=CHELLY_PREPARE_CACHE=/home/warashi/.cache/chelly-prepare" ];
        state = true;
        sharedState = false;
        next = true;
        agentState = [ ];
      };
    };
    # 準備も agent と同じく chelly-go-proxy から private な Go module を取る。
    test-mac-prepare-fetches-private-go-modules-through-go-proxy = {
      expr =
        let
          home = chellyHomeConfig {
            pkgs = athenaPkgs;
            hostHomeModule = ../../hosts/athena/homes/chelly.nix;
            extraModules = [
              {
                warashi.chelly.prepare.enable = true;
                warashi.chelly.goProxy.allow = [ "github.com/acme/private" ];
              }
            ];
          };
        in
        lib.filter (lib.hasPrefix "--env=GO") home.warashi.chelly.prepare.package.runArgs;
      expected = [
        "--env=GONOSUMDB=github.com/acme/private"
        "--env=GOPROXY=http://host.containers.internal:3140,https://proxy.golang.org"
      ];
    };
    # token は中継を立てる入口にだけ path で渡し、image と準備の run 引数には載せない。
    test-mac-prepare-relays-private-npm-registry-and-fetches-images = {
      expr =
        let
          home = chellyHomeConfig {
            pkgs = athenaPkgs;
            hostHomeModule = ../../hosts/athena/homes/chelly.nix;
            extraModules = [
              {
                warashi.chelly.prepare = {
                  enable = true;
                  npmRegistry.tokenFile = "/run/secrets/npm-token";
                  images = [
                    "docker.io/library/postgres:17"
                    "ghcr.io/acme/tool:1"
                  ];
                };
              }
            ];
          };
          inherit (home.warashi.chelly.prepare) package;
        in
        {
          token = lib.hasInfix "CHELLY_PREPARE_NPM_TOKEN_FILE /run/secrets/npm-token" package.installPhase;
          runArgs = lib.filter (lib.hasInfix "npm-token") package.runArgs;
          images = lib.filter (lib.hasPrefix "--env=CHELLY_PREPARE_IMAGES=") package.runArgs;
        };
      expected = {
        token = true;
        runArgs = [ ];
        images = [ "--env=CHELLY_PREPARE_IMAGES=docker.io/library/postgres:17 ghcr.io/acme/tool:1" ];
      };
    };
    test-linux-prepare-keeps-guest-memory-like-agents = {
      expr =
        let
          home = chellyHomeConfig {
            pkgs = hestiaPkgs;
            hostHomeModule = {
              warashi.chelly = {
                enable = true;
                uid = 1000;
                gid = 100;
                prepare.enable = true;
                remote = {
                  uri = vmUri;
                  identity = vmIdentity;
                };
              };
            };
          };
        in
        {
          inherit (home.warashi.chelly.prepare.package) hostArgs;
          entry = home.warashi.chelly.runEntry == lib.getExe home.warashi.chelly.prepare.package;
        };
      expected = {
        hostArgs = [
          "--oom-score-adj=1000"
          "--log-driver=none"
        ];
        entry = true;
      };
    };
    # セッション間メッセージのため、NixOS と同じく anchor の pid namespace と socket の置き場を共有する。
    test-mac-dedicated-agents-share-session-messaging = {
      expr =
        let
          wrapper = lib.findFirst (
            package: (package.name or "") == "chelly-wrapper"
          ) null darwinChellyHome.home.packages;
        in
        {
          init = macHome.warashi.chelly.settings.init or null;
          pid = lib.filter (lib.hasPrefix "--pid=") macRunArgs;
          sockets = lib.filter (lib.hasSuffix ":/run/chelly/cc-socks:U") macRunArgs;
          anchor = lib.hasInfix "/bin/chelly-pid-anchor" wrapper.script.text;
        };
      expected = {
        init = false;
        pid = [ "--pid=container:chelly-pid" ];
        sockets = [ "--volume=chelly-messaging:/run/chelly/cc-socks:U" ];
        anchor = true;
      };
    };
    # 本人の podman は host のまま使えるよう、専用入口から呼ぶ podman だけを guest に向ける。
    test-linux-remote-wrapper-targets-vm-only = {
      expr =
        let
          text = (findWrapper linuxRemoteChellyHome).script.text;
          exports = lib.filter (lib.hasPrefix "export CONTAINER_") (lib.splitString "\n" text);
        in
        {
          inherit exports;
          exportsFirst = lib.hasPrefix "#!${hestiaPkgs.runtimeShell}\nexport CONTAINER_" text;
          ownerPodmanConfig = linuxRemoteChellyHome.services.podman.enable;
          podman = installsPodman linuxRemoteChellyHome;
          macExports = lib.hasInfix "CONTAINER_" (findWrapper darwinChellyHome).script.text;
        };
      expected = {
        exports = [
          "export CONTAINER_HOST=${lib.escapeShellArg vmUri}"
          "export CONTAINER_SSHKEY=${lib.escapeShellArg vmIdentity}"
        ];
        exportsFirst = true;
        ownerPodmanConfig = false;
        podman = true;
        macExports = false;
      };
    };
    # guest の mem はコンテナの --memory の合計より小さい。OOM で podman や sshd が落ちると
    # host から guest に入れなくなるので、agent を先に選ばせる。
    test-linux-remote-agents-are-oom-victims-first = {
      expr = {
        linux = lib.filter (lib.hasPrefix "--oom-score-adj=") linuxRemoteChellyHome.warashi.chelly.runtime_options.podman.run;
        mac = lib.filter (lib.hasPrefix "--oom-score-adj=") macRunArgs;
      };
      expected = {
        linux = [ "--oom-score-adj=1000" ];
        mac = [ ];
      };
    };
    # guest の / は tmpfs なので、journald に写した agent の出力は guest のメモリに積もる。
    test-linux-remote-agents-do-not-log-to-guest-journal = {
      expr = {
        linux = lib.filter (lib.hasPrefix "--log-driver=") linuxRemoteChellyHome.warashi.chelly.runtime_options.podman.run;
        mac = lib.filter (lib.hasPrefix "--log-driver=") macRunArgs;
      };
      expected = {
        linux = [ "--log-driver=none" ];
        mac = [ ];
      };
    };
    # hestia の guest の volume は NVMe にあるので、コンテナの /tmp は size 付きの tmpfs にする。
    test-hestia-agents-keep-tmp-in-memory = {
      expr = lib.filter (lib.hasPrefix "--tmpfs=/tmp:") linuxHome.warashi.chelly.runtime_options.podman.run;
      expected = [ "--tmpfs=/tmp:rw,exec,nosuid,nodev,size=4g,mode=1777" ];
    };
    test-linux-chelly-requires-remote-vm = {
      expr = {
        withoutRemote = evaluates (chellyHomeConfig {
          pkgs = hestiaPkgs;
          hostHomeModule = {
            warashi.chelly = {
              enable = true;
              uid = 1000;
              gid = 100;
            };
          };
        });
        withRemote = evaluates linuxRemoteChellyHome;
      };
      expected = {
        withoutRemote = false;
        withRemote = true;
      };
    };
    test-mac-dedicated-wrapper-ships-completions = {
      expr =
        let
          wrapper = lib.findFirst (
            package: (package.name or "") == "chelly-wrapper"
          ) null darwinChellyHome.home.packages;
        in
        {
          name = wrapper.completions.name or null;
          joined = lib.elem "${wrapper.completions or ""}" wrapper.paths;
        };
      expected = {
        name = "chelly-completions";
        joined = true;
      };
    };
  };
in
assert lib.assertMsg (tests == [ ]) (builtins.toJSON tests);
runCommand "chelly-config-check"
  {
    nativeBuildInputs = [
      bash
      coreutils
      gawk
      git
      jq
      nix
    ];
  }
  # 作業場所を $out ではなく $TMPDIR に置くのは、実 nix の入れ子 store や cache、
  # 実 nix の store path を埋め込んだラッパーを check の出力に残さないため。
  # 判定に使う出力は失敗時に build log へ出るので、$out には何も写さない。
  ''
    ${bash}/bin/bash ${./entrypoint-test.sh} ${./Dockerfile} "$TMPDIR/entrypoint-test" ${nix}/bin/nix ${stdenv.hostPlatform.system}
    mkdir "$out"
  ''
