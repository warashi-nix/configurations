{
  lib,
  runCommand,
  python3,
  hestiaSystem,
}:
let
  hestia = hestiaSystem.config;
  agent = hestia.users.users.chelly-agent or { };
  owner = hestia.users.users.warashi;
  workspacesGid = hestia.users.groups.chelly-workspaces.gid;
  runnerRules = lib.filter (rule: rule.runAs == "chelly-agent") hestia.security.sudo.extraRules;
  runnerCommand = (lib.head (lib.head runnerRules).commands).command;
  ownerHome = hestia.home-manager.users.warashi;
  launcherNames = map (package: package.name or "") hestia.environment.systemPackages;
  launcher = lib.findFirst (
    package: (package.name or "") == "chelly"
  ) null hestia.environment.systemPackages;
  tests = lib.runTests {
    # build の通信は agent と同じ uid から出るので、build の期間を journal の印で挟み、
    # 外向き通信の記録の許可リストの候補から外せるようにする。
    test-build-is-marked-in-journal = {
      expr = lib.mapAttrs (
        _: hook: builtins.match ".*/bin/logger -t chelly-egress-build (build-[a-z]+)\n" hook
      ) hestia.warashi.chelly-agent.buildHooks;
      expected = {
        before = [ "build-start" ];
        after = [ "build-end" ];
      };
    };
    # 本人の home には chelly が無いので、専用入口をそのまま chelly として呼ぶ。
    test-launcher-is-named-chelly = {
      expr = {
        chelly = lib.elem "chelly" launcherNames;
        chellyAgent = lib.elem "chelly-agent" launcherNames;
      };
      expected = {
        chelly = true;
        chellyAgent = false;
      };
    };
    test-disabled-agent-keeps-existing-proxy-access = {
      expr =
        let
          disabled =
            (hestiaSystem.extendModules {
              modules = [ { warashi.chelly-agent.enable = lib.mkForce false; } ];
            }).config;
        in
        {
          accountExists = disabled.users.users ? chelly-agent;
          socketMode = disabled.systemd.sockets.chelly-nix-proxy.socketConfig.SocketMode;
          secretExists = disabled.sops.secrets ? chelly-agent-dotenv;
          envfiles = disabled.warashi.chelly-agent.envfiles;
        };
      expected = {
        accountExists = false;
        socketMode = "0600";
        secretExists = false;
        envfiles = [ ];
      };
    };
    test-agent-gets-only-dedicated-model-envfile = {
      expr =
        let
          secret = hestia.sops.secrets.chelly-agent-dotenv or { };
        in
        {
          owner = secret.owner or null;
          group = secret.group or null;
          mode = secret.mode or null;
          key = secret.key or null;
          path = secret.path or null;
          neededForUsers = secret.neededForUsers or null;
          envfiles = hestia.warashi.chelly-agent.envfiles;
        };
      expected = {
        owner = "chelly-agent";
        group = "chelly-agent";
        mode = "0400";
        key = "chelly-agent-dotenv";
        path = "/run/secrets/chelly-agent-dotenv";
        neededForUsers = false;
        envfiles = [ "/run/secrets/chelly-agent-dotenv" ];
      };
    };
    test-agent-cannot-join-trusted-nix-group = {
      expr =
        let
          unsafe =
            (hestiaSystem.extendModules {
              modules = [ { users.users.chelly-agent.extraGroups = [ "wheel" ]; } ];
            }).config;
        in
        lib.any (
          assertion:
          assertion.message == "chelly-agent must not be a trusted Nix user or belong to a trusted Nix group"
          && !assertion.assertion
        ) unsafe.assertions;
      expected = true;
    };
    test-only-owner-can-start-agent-runner = {
      expr = map (rule: {
        inherit (rule) users groups;
        options = map (command: command.options) rule.commands;
      }) runnerRules;
      expected = [
        {
          users = [ "warashi" ];
          groups = [ ];
          options = [
            [
              "NOPASSWD"
              "NOSETENV"
            ]
          ];
        }
      ];
    };
    test-agent-has-private-home = {
      expr = {
        home = agent.home or null;
        mode = agent.homeMode or null;
      };
      expected = {
        home = "/var/lib/chelly-agent";
        mode = "700";
      };
    };
    test-agent-has-no-owner-privileges = {
      expr = agent.extraGroups or [ ];
      expected = [ "chelly-workspaces" ];
    };
    test-agent-has-independent-subordinate-ids = {
      expr =
        lib.all (
          range:
          range.count >= 196608
          && lib.all (
            other:
            range.startUid + range.count <= other.startUid || other.startUid + other.count <= range.startUid
          ) owner.subUidRanges
        ) (agent.subUidRanges or [ ])
        && (agent.subUidRanges or [ ]) != [ ];
      expected = true;
    };
    test-agent-has-independent-subordinate-gids = {
      expr =
        let
          ranges = lib.filter (range: range.startGid != workspacesGid) (agent.subGidRanges or [ ]);
        in
        lib.all (
          range:
          range.count >= 196608
          && lib.all (
            other:
            range.startGid + range.count <= other.startGid || other.startGid + other.count <= range.startGid
          ) owner.subGidRanges
        ) ranges
        && ranges != [ ];
      expected = true;
    };
    # 作業領域のグループをコンテナへ対応させるには、newgidmap が許す subgid に含まれている必要がある。
    test-agent-can-map-workspaces-group = {
      expr = lib.filter (range: range.startGid == workspacesGid) (agent.subGidRanges or [ ]);
      expected = [
        {
          startGid = workspacesGid;
          count = 1;
        }
      ];
    };
    test-workspaces-group-keeps-allocated-gid = {
      expr = workspacesGid;
      expected = 988;
    };
    test-agent-can-use-untrusted-proxy = {
      expr = hestia.systemd.sockets.chelly-nix-proxy.socketConfig.SocketGroup or null;
      expected = "chelly-agent";
    };
    test-proxy-keeps-untrusted-identity = {
      expr = hestia.systemd.services."chelly-nix-proxy@".serviceConfig.User;
      expected = "chelly-nix-proxy";
    };
    test-primary-user-keeps-private-home = {
      expr = owner.homeMode;
      expected = "700";
    };
    test-primary-user-can-view-workspaces = {
      expr = lib.elem "chelly-workspaces" owner.extraGroups;
      expected = true;
    };
  };
in
assert lib.assertMsg (tests == [ ]) (builtins.toJSON tests);
runCommand "chelly-agent-config-check"
  {
    nativeBuildInputs = [ python3 ];
  }
  ''
    test -f ${hestia.environment.etc.sudoers.source}

    # 専用環境へ配る設定は、本人の home-manager が host の ~/.claude に書くものと同じ生成物だけ。
    test -f ${ownerHome.warashi.claude.bundle}/CLAUDE.md
    test -f ${ownerHome.warashi.claude.bundle}/settings.json
    test -f ${ownerHome.warashi.claude.bundle}/output-styles/grilling.md
    test -f ${ownerHome.warashi.claude.bundle}/skills/pair-programming/SKILL.md
    grep -Fq '"outputStyle": "grilling"' ${ownerHome.warashi.claude.bundle}/settings.json
    test -f ${ownerHome.warashi.copilot.bundle}/copilot-instructions.md
    # grilling は subagent に渡らない custom agent にだけ載り、指示ファイルには載らないこと。
    if grep -Fq 'grilling' ${ownerHome.warashi.copilot.bundle}/copilot-instructions.md; then
      echo "copilot-instructions.md must not carry grilling" >&2
      exit 1
    fi
    grep -Fq 'name: grilling' ${ownerHome.warashi.copilot.bundle}/agents/grilling.agent.md
    # Copilot CLI の base prompt が調査量と応答量を抑えるため、grilling の補足が agent に載っていること。
    grep -Fq '# grilling の Copilot CLI 向け補足' ${ownerHome.warashi.copilot.bundle}/agents/grilling.agent.md
    test -f ${ownerHome.warashi.copilot.bundle}/settings.json
    test -f ${ownerHome.warashi.copilot.bundle}/skills/pair-programming/SKILL.md
    # 補完は runner を通さずに返す。runner は作業領域の外での起動を拒むので、
    # 通すと領域外では補完が効かない。check の sandbox には sudo が無いので、ここで通れば迂回できている。
    test -f ${launcher}/share/fish/vendor_completions.d/chelly.fish
    test -f ${launcher}/share/bash-completion/completions/chelly.bash
    ${launcher}/bin/chelly __complete "" | grep -q '^build'
    # --handoff の名前は handoff-session が答える。本体は未知の flag として :0 を返す。
    ${launcher}/bin/chelly __complete --handoff "" | grep -Fxq ':4'
    # 横断セッションは handoff-session が brainium に移って起動する。runner は領域の外の cwd を
    # 拒むので、本人の home などから打っても通るよう、入口で領域に入ってから runner を呼ぶ。
    grep -Fxq '  --handoff) cd -- /srv/chelly-workspaces ;;' ${launcher}/bin/chelly
    if ${runnerCommand} run >stdout 2>stderr; then
      echo "agent runner accepted a different account" >&2
      exit 1
    fi
    test ! -s stdout
    grep -Fxq "chelly-agent: run through the chelly launcher" stderr
    # podman は bind mount の元を作らないので、handoff clone の mount 元は runner が毎回用意する。
    # mode は chelly-handoff create と同じ umask で、親の setgid から chelly-workspaces を引き継ぐ。
    grep -Fq '(umask 0027 && mkdir -p -- /srv/chelly-workspaces/github.com/Warashi/brainium/brainium)' ${runnerCommand}
    # anchor は chelly と同じ podman の storage に作るので、同じ環境変数で呼ぶ。
    grep -Eq '^env -i "\$\{agent_env\[@\]\}" /nix/store/[^ ]*/bin/chelly-pid-anchor$' ${runnerCommand}
    # --handoff NAME で同じ名前の clone を集めるため、本体は handoff-session 経由で起動する。
    grep -Eq '^exec env -i "\$\{agent_env\[@\]\}" /nix/store/[^ ]*/bin/chelly-handoff-session "\$@"$' ${runnerCommand}

    python3 - \
      ${hestia.environment.etc."chelly-agent/chelly/config.toml".source} \
      ${hestia.environment.etc."chelly-agent/chelly/Dockerfile".source} <<'PY'
    import os
    import sys
    import tomllib

    with open(sys.argv[1], "rb") as source:
        config = tomllib.load(source)
    with open(sys.argv[2]) as source:
        assert source.readline().strip() == "FROM docker.io/library/debian:stable"
    mounts = config["additional_mounts"]
    assert "/nix:/nix:ro" in mounts, mounts
    assert "/run/chelly-nix:/nix/var/nix/daemon-socket:ro" in mounts, mounts
    assert "claude-state:/home/warashi/.claude" in mounts, mounts
    assert "copilot-state:/home/warashi/.copilot" in mounts, mounts
    # 本人の home は専用ユーザーに見せない。brainium は本人の clone ではなく
    # 専用領域の handoff clone を、コンテナ内では本人の CLAUDE.md と同じ path に見せる。
    assert not any(mount.startswith("/home/") for mount in mounts), mounts
    # ghq の親ではなく clone 単体を見せ、コンテナ内で ghq get した clone を専用領域に残さない。
    assert [m for m in mounts if ":/home/warashi/ghq/" in m] == [
        "/srv/chelly-workspaces/github.com/Warashi/brainium/brainium:/home/warashi/ghq/github.com/Warashi/brainium"
    ], mounts
    assert not any("brainium" in mount and not mount.startswith("/srv/chelly-workspaces/") for mount in mounts), mounts
    assert config["env_files"] == ["/run/secrets/chelly-agent-dotenv"], config["env_files"]
    assert config["inherit_env"] == ["COLORTERM", "TERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION"]
    run = next(item["args"] for item in config["runtime_options"]
               if item["runtime"] == "podman" and item["subcommand"] == "run")
    # 作業 clone のグループをコンテナ内でも同じ gid に見せ、所属させる。
    # --gidmap は --userns と併用できないので、keep-id 相当も対応表で渡す。
    assert not any(arg.startswith("--userns") for arg in run), run
    assert "--uidmap=+u1000:0:1" in run, run
    assert "--gidmap=+g100:0:1" in run, run
    assert "--gidmap=+g988:@988" in run, run
    assert "--group-add=988" in run, run
    assert "--env=CLAUDE_CONFIG_DIR=/home/warashi/.claude" in run, run
    assert "--env=IS_DEMO=1" in run, run
    # セッション間メッセージのため、全コンテナで anchor の pid namespace と socket の置き場を共有する。
    assert config["init"] is False, config
    assert "--pid=container:chelly-pid" in run, run
    assert "--volume=chelly-messaging:/run/chelly/cc-socks:U" in run, run
    # 配布 bundle は /nix の read-only mount 越しに store path で渡す。
    config_env = [arg for arg in run if arg.startswith("--env=CHELLY_AGENT_CONFIG=")]
    assert len(config_env) == 1, run
    bundle = config_env[0].split("=", 2)[2]
    assert bundle.startswith("/nix/store/"), bundle
    for path in ("claude/CLAUDE.md", "claude/settings.json", "claude/output-styles/grilling.md",
                 "copilot/copilot-instructions.md", "copilot/settings.json",
                 "copilot/agents/grilling.agent.md",
                 "copilot/skills/pair-programming/SKILL.md"):
        assert os.path.isfile(os.path.join(bundle, path)), path
    PY
    touch "$out"
  ''
