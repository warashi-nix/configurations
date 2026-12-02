{
  lib,
  runCommand,
  hestiaSystem,
}:
let
  hestia = hestiaSystem.config;
  vm = hestia.microvm.vms.chelly;
  guest = vm.config.config;
  shares = lib.listToAttrs (
    map (share: lib.nameValuePair share.mountPoint share) guest.microvm.shares
  );
  tap = lib.head guest.microvm.interfaces;
  tests = lib.runTests {
    # 境界は VM だけにする。host で agent を動かす専用ユーザーと nix の proxy は持たない。
    test-host-runs-no-agent-outside-vm = {
      expr = {
        agent = hestia.users.users ? chelly-agent;
        proxy = hestia.users.users ? chelly-nix-proxy;
      };
      expected = {
        agent = false;
        proxy = false;
      };
    };
    test-vm-starts-with-host = {
      expr = {
        host = hestia.microvm.host.enable;
        autostart = vm.autostart;
      };
      expected = {
        host = true;
        autostart = true;
      };
    };
    # コンテナごとの --memory の合計が VM を超えるのを許し、足りないときは guest の中で止める。
    test-vm-bounds-memory-for-host = {
      expr = {
        inherit (guest.microvm) mem vcpu balloon;
      };
      expected = {
        mem = 16384;
        vcpu = 10;
        balloon = true;
      };
    };
    # guest の nix は host の daemon にも store にも頼らない。
    test-guest-does-not-share-host-store = {
      expr = {
        storeShared = lib.any (share: share.source == "/nix/store") guest.microvm.shares;
        inherit (guest.microvm) storeOnDisk;
        daemon = guest.nix.enable;
      };
      expected = {
        storeShared = false;
        storeOnDisk = true;
        daemon = false;
      };
    };
    # host から VM に見せるのは専用 clone と設定の実体だけ。
    test-guest-sees-only-dedicated-dirs = {
      expr = lib.mapAttrs (_: share: {
        inherit (share) source proto readOnly;
      }) shares;
      expected = {
        "/srv/chelly-workspaces" = {
          source = "/srv/chelly-workspaces";
          proto = "virtiofs";
          readOnly = false;
        };
        "/home/warashi/.local/share/chelly" = {
          source = "/home/warashi/.local/share/chelly";
          proto = "virtiofs";
          readOnly = true;
        };
      };
    };
    # podman は guest の中で bind mount の元を探すので、本人の専用入口が mount する host の
    # path は VM に共有した領域の中に限る。
    test-agent-mount-sources-are-shared-with-vm = {
      expr = lib.filter (
        mount:
        lib.hasPrefix "/" mount
        && !(lib.any (share: lib.hasPrefix "${share.source}/" mount) guest.microvm.shares)
      ) hestia.home-manager.users.warashi.warashi.chelly.settings.additional_mounts;
      expected = [ ];
    };
    # root の virtiofsd が file handle で共有の外へ届かないようにする。
    test-virtiofsd-stays-inside-shares = {
      expr = guest.microvm.virtiofsd.inodeFileHandles;
      expected = "never";
    };
    # host の nftables が guest の通信を interface で拾える。
    test-guest-traffic-uses-host-tap = {
      expr = {
        inherit (tap) type id;
        hostAddress = hestia.systemd.network.networks."40-chelly-vm".address;
      };
      expected = {
        type = "tap";
        id = "vm-chelly";
        hostAddress = [ "10.231.0.1/30" ];
      };
    };
    # virtiofs は uid をそのまま見せるので、host の本人と同じ uid で clone を書く。
    test-guest-owner-matches-host-owner = {
      expr = {
        inherit (guest.users.users.warashi) uid linger;
        podman = guest.virtualisation.podman.enable;
      };
      expected = {
        uid = 1000;
        linger = true;
        podman = true;
      };
    };
    # agent は guest の本人の uid で書くので、virtiofs で見せる作業領域も本人が持つ。
    test-workspaces-belong-to-owner = {
      expr = lib.elem "d /srv/chelly-workspaces 0700 warashi users - -" hestia.systemd.tmpfiles.rules;
      expected = true;
    };
    # 本人の専用入口が、guest の rootless podman に入る。
    test-owner-chelly-targets-guest-podman = {
      expr = hestia.home-manager.users.warashi.warashi.chelly.remote.uri;
      expected = "ssh://warashi@10.231.0.2/run/user/1000/podman/podman.sock";
    };
    # image・named volume・会話は VM を作り直しても残す。
    test-guest-keeps-podman-storage = {
      expr = map (volume: volume.mountPoint) guest.microvm.volumes;
      expected = [ "/home" ];
    };
    test-podman-remote-reaches-guest-over-tap-only = {
      expr = {
        listen = guest.services.openssh.listenAddresses;
        password = guest.services.openssh.settings.PasswordAuthentication;
        keys = guest.users.users.warashi.openssh.authorizedKeys.keys;
      };
      expected = {
        listen = [
          {
            addr = "10.231.0.2";
            port = 22;
          }
        ];
        password = false;
        keys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINOGyCxmjFL6+imx+jKueQrItNbKqWsjXjh3TFkUXJps chelly-vm"
        ];
      };
    };
  };
in
assert lib.assertMsg (tests == [ ]) (builtins.toJSON tests);
runCommand "chelly-vm-config-check" { } ''
  test -x ${guest.system.build.toplevel}/init
  touch "$out"
''
