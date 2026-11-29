{
  config,
  lib,
  pkgs,
  ...
}:
let
  uid = config.users.users.chelly-agent.uid;
  dnsPort = 5300;
  nflogGroup = 1;
  mark = event: ''
    ${pkgs.util-linux}/bin/logger -t chelly-egress-build ${event}
  '';
in
{
  # chelly-agent の uid が出す通信の宛先を、通信を変えずに journal へ記録する。
  # pasta はコンテナの通信をホストのソケットで出すので、uid で拾える。
  config = lib.mkIf config.warashi.chelly-agent.enable {
    # build の通信も同じ uid から出るので、build の期間を印で挟んで許可リストの候補から
    # 外せるようにする。
    warashi.chelly-agent.buildHooks = {
      before = mark "build-start";
      after = mark "build-end";
    };

    networking.nftables.tables.chelly-egress-log = {
      family = "inet";
      content = ''
        chain nat-output {
          type nat hook output priority dstnat; policy accept;
          meta skuid != ${toString uid} return
          meta l4proto { tcp, udp } th dport 53 counter redirect to :${toString dnsPort}
          ip daddr 127.0.0.0/8 counter return
          ip6 daddr ::1 counter return
          counter log prefix "chelly-egress: " level info
        }

        # ClientHello が載る接続の始めの数 packet だけを、SNI を読む tshark に写す。
        chain sni-output {
          type filter hook output priority filter; policy accept;
          meta skuid ${toString uid} th dport 443 ct original packets 1-6 counter log group ${toString nflogGroup}
        }
      '';
    };

    services.unbound = {
      enable = true;
      # ホストの resolver は resolved のまま変えない。
      resolveLocalQueries = false;
      # 検証は今どおり resolved に任せ、答えを変えない。
      enableRootTrustAnchor = false;
      settings = {
        server = {
          port = dnsPort;
          # 受けるのは loopback だけで、redirect された問い合わせの送信元はホストの
          # どのアドレスにもなりうる。
          access-control = [
            "0.0.0.0/0 allow"
            "::/0 allow"
          ];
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
      description = "Log the TLS and QUIC server names chelly-agent connects to";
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
