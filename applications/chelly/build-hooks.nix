# `chelly build` の前後に hook を走らせる。macOS の wrapper と NixOS の launcher が使う。
{ lib }:
{
  option = lib.mkOption {
    type = lib.types.submodule {
      options = {
        before = lib.mkOption {
          type = lib.types.lines;
          default = "";
          description = "`chelly build` の前に本人の権限で走らせるシェル。";
        };
        after = lib.mkOption {
          type = lib.types.lines;
          default = "";
          description = "`chelly build` の後に、失敗や中断のときも走らせるシェル。";
        };
      };
    };
    default = { };
    description = "`chelly build` の前後に走らせる hook。";
  };

  # wrapper の末尾に置くシェルを返す。build 以外と hook が無いときは command に exec する。
  #
  # build の間は INT・TERM・HUP を ':' で受ける。無視にすると子にも引き継がれて build を
  # 止められず、受けないと wrapper が先に終わって後の hook が走らない。
  wrap =
    { before, after }:
    command:
    if before == "" && after == "" then
      ''exec ${command} "$@"''
    else
      lib.removeSuffix "\n" ''
        if [[ "''${1:-}" == build ]]; then
          ${before}
          trap ':' INT TERM HUP
          build_status=0
          ${command} "$@" || build_status=$?
          trap - INT TERM HUP
          ${after}
          exit "$build_status"
        fi
        exec ${command} "$@"
      '';
}
