{
  lib,
  runCommand,
  hestia,
}:
let
  table = hestia.networking.nftables.tables.chelly-egress-log;
  unbound = hestia.services.unbound;
  hooks = hestia.home-manager.users.warashi.warashi.chelly.buildHooks;
  tests = lib.runTests {
    # guest の通信は host の tap から入るので、その interface で拾う。
    test-log-matches-guest-tap = {
      expr = {
        inherit (table) family;
        tap = lib.hasInfix ''iifname "vm-chelly"'' table.content;
      };
      expected = {
        family = "inet";
        tap = true;
      };
    };
    # guest の問い合わせは redirect で tap の host 側アドレスに届くので、unbound はそこで受ける。
    # tap は VM の起動まで無いので、アドレスが付く前から bind する。
    test-dns-log-listens-on-tap = {
      expr = {
        inherit (unbound) enable resolveLocalQueries;
        inherit (unbound.settings.server)
          interface
          port
          access-control
          ip-freebind
          log-queries
          ;
        firewall = {
          inherit (hestia.networking.firewall.interfaces.vm-chelly) allowedUDPPorts allowedTCPPorts;
        };
      };
      expected = {
        enable = true;
        resolveLocalQueries = false;
        interface = [ "10.231.0.1" ];
        port = 5300;
        access-control = [ "10.231.0.1/30 allow" ];
        ip-freebind = true;
        log-queries = true;
        firewall = {
          allowedUDPPorts = [
            53
            5300
          ];
          allowedTCPPorts = [
            53
            5300
          ];
        };
      };
    };
    # guest で動く chelly build の通信も tap を通るので、期間を印で挟む。
    test-build-is-marked = {
      expr = {
        before = lib.hasInfix "chelly-egress-build build-start" hooks.before;
        after = lib.hasInfix "chelly-egress-build build-end" hooks.after;
      };
      expected = {
        before = true;
        after = true;
      };
    };
    test-sni-is-logged = {
      expr = hestia.systemd.services.chelly-egress-sni.wantedBy;
      expected = [ "multi-user.target" ];
    };
  };
in
assert lib.assertMsg (tests == [ ]) (builtins.toJSON tests);
runCommand "hestia-chelly-egress-log-config-check" { } ''
  touch "$out"
''
