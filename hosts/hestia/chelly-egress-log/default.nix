{
  config,
  lib,
  pkgs,
  ...
}:
let
  owner = config.warashi.username;
  vmNetwork = config.systemd.network.networks."40-chelly-vm";
  tap = vmNetwork.matchConfig.Name;
  tapAddress = lib.head vmNetwork.address;
  hostAddress = lib.head (lib.splitString "/" tapAddress);
  dnsPort = 5300;
  nflogGroup = 1;
  mark = event: ''
    ${pkgs.util-linux}/bin/logger -t chelly-egress-build ${event}
  '';
in
{
  # chelly の VM が出す通信の宛先を、通信を変えずに journal へ記録する。
  # guest の通信は host の tap から入って NAT で出ていくので、入ってきた interface で拾う。
  config = lib.mkIf config.warashi.chelly-vm.enable {
    # chelly build も guest の podman で動き同じ tap を通るので、build の期間を印で挟んで
    # 許可リストの候補から外せるようにする。
    home-manager.users.${owner}.warashi.chelly.buildHooks = {
      before = mark "build-start";
      after = mark "build-end";
    };

    networking.nftables.tables.chelly-egress-log = {
      family = "inet";
      content = ''
        chain nat-prerouting {
          type nat hook prerouting priority dstnat; policy accept;
          iifname != "${tap}" return
          meta l4proto { tcp, udp } th dport 53 counter redirect to :${toString dnsPort}
          counter log prefix "chelly-egress: " level info
        }

        # ClientHello が載る接続の始めの数 packet だけを、SNI を読む tshark に写す。
        chain sni-forward {
          type filter hook forward priority filter; policy accept;
          iifname "${tap}" th dport 443 ct original packets 1-6 counter log group ${toString nflogGroup}
        }
      '';
    };

    # redirect は宛先を tap の host 側アドレスに書き換えるので、input で受ける。
    networking.firewall.interfaces.${tap} = {
      allowedUDPPorts = [ dnsPort ];
      allowedTCPPorts = [ dnsPort ];
    };

    services.unbound = {
      enable = true;
      # ホストの resolver は resolved のまま変えない。
      resolveLocalQueries = false;
      # 検証は今どおり resolved に任せ、答えを変えない。
      enableRootTrustAnchor = false;
      settings = {
        server = {
          interface = [ hostAddress ];
          port = dnsPort;
          # tap は VM が起動するまで無い。
          ip-freebind = true;
          # unbound は netblock のホスト部を落とすので、tap のアドレスで guest 側を含む。
          access-control = [ "${tapAddress} allow" ];
          do-not-query-localhost = false;
          log-queries = true;
        };
        forward-zone = [
          {
            name = ".";
            forward-addr = "127.0.0.53";
          }
        ];
      };
    };

    # 透過 proxy で SNI を読むと、SNI と宛先 IP の食い違いや、サーバーから話し始める
    # 443 で通信が変わる。写しを読むだけにして経路を変えない。
    systemd.services.chelly-egress-sni = {
      description = "Log the TLS and QUIC server names the chelly VM connects to";
      after = [ "nftables.service" ];
      wantedBy = [ "multi-user.target" ];
      environment.HOME = "%t/chelly-egress-sni";
      # tshark に直接 capture させると、捕らえた packet を一時ファイルに書き続ける。
      # dumpcap から pipe で渡してディスクに残さない。-M は、長く動かすと溜まり続ける
      # dissector の状態を捨てる間隔。
      script = ''
        ${pkgs.wireshark-cli}/bin/dumpcap -q -i nflog:${toString nflogGroup} -w - |
          ${pkgs.wireshark-cli}/bin/tshark -n -l -r - -M 10000 \
            -Y 'tls.handshake.type == 1' -T fields -E separator=/s \
            -e ip.dst -e ipv6.dst -e tcp.dstport -e udp.dstport \
            -e tls.handshake.extensions_server_name
      '';
      serviceConfig = {
        DynamicUser = true;
        RuntimeDirectory = "chelly-egress-sni";
        AmbientCapabilities = [
          "CAP_NET_ADMIN"
          "CAP_NET_RAW"
        ];
        CapabilityBoundingSet = [
          "CAP_NET_ADMIN"
          "CAP_NET_RAW"
        ];
        # dumpcap が落ちると tshark は入力の終わりで正常終了する。
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
