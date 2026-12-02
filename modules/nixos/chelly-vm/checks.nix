{
  lib,
  runCommand,
  hestiaSystem,
}:
let
  hestia = hestiaSystem.config;
  enabled =
    (hestiaSystem.extendModules {
      modules = [
        {
          warashi.chelly-vm = {
            enable = lib.mkForce true;
            authorizedKeys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIChellyVmCheckKey check" ];
          };
        }
      ];
    }).config;
  vm = enabled.microvm.vms.chelly;
  guest = vm.config.config;
  shares = lib.listToAttrs (
    map (share: lib.nameValuePair share.mountPoint share) guest.microvm.shares
  );
  tap = lib.head guest.microvm.interfaces;
  tests = lib.runTests {
    # 有効にするまで、VM を宣言しないホストと同じく microvm の host 機能を入れない。
    test-disabled-adds-no-vm-host = {
      expr = {
        host = hestia.microvm.host.enable;
        vms = lib.attrNames hestia.microvm.vms;
      };
      expected = {
        host = false;
        vms = [ ];
      };
    };
    test-vm-starts-with-host = {
      expr = {
        host = enabled.microvm.host.enable;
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
    # root の virtiofsd が file handle で共有の外へ届かないようにする。
    test-virtiofsd-stays-inside-shares = {
      expr = guest.microvm.virtiofsd.inodeFileHandles;
      expected = "never";
    };
    # host の nftables が guest の通信を interface で拾える。
    test-guest-traffic-uses-host-tap = {
      expr = {
        inherit (tap) type id;
        hostAddress = enabled.systemd.network.networks."40-chelly-vm".address;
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
      expr = lib.elem "d /srv/chelly-workspaces 0700 warashi users - -" enabled.systemd.tmpfiles.rules;
      expected = true;
    };
    # 本人の専用入口が、guest の rootless podman に入る。
    test-owner-chelly-targets-guest-podman = {
      expr = enabled.home-manager.users.warashi.warashi.chelly.remote.uri;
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
        keys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIChellyVmCheckKey check" ];
      };
    };
  };
in
assert lib.assertMsg (tests == [ ]) (builtins.toJSON tests);
runCommand "chelly-vm-config-check" { } ''
  test -x ${guest.system.build.toplevel}/init
  touch "$out"
''
