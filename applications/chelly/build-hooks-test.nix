{
  lib,
  runCommand,
  util-linux,
  writeShellScript,
}:
let
  wrapBuild = (import ./build-hooks.nix { inherit lib; }).wrap;
  # chelly の代わりに、呼ばれた引数を記録し、FAKE_STATUS で終わる。SLEEP があれば INT を
  # 受けるまで待つ。
  fakeChelly = writeShellScript "fake-chelly" ''
    echo "chelly $*" >>"$OUT"
    if [ -n "''${SLEEP:-}" ]; then
      trap 'echo "chelly interrupted" >>"$OUT"; exit 130' INT
      sleep 5 &
      wait
    fi
    exit "''${FAKE_STATUS:-0}"
  '';
  hooked = writeShellScript "hooked" (
    wrapBuild {
      before = ''echo before >>"$OUT"'';
      after = ''echo after >>"$OUT"'';
    } fakeChelly
  );
  plain = writeShellScript "plain" (
    wrapBuild {
      before = "";
      after = "";
    } fakeChelly
  );
in
runCommand "chelly-build-hooks-test" { } ''
  set -eu
  fail() { echo "FAIL: $*" >&2; cat "$OUT" >&2; exit 1; }
  export OUT=$TMPDIR/out

  # build の前後に hook を走らせ、chelly の終了コードを返す。
  : >"$OUT"
  status=0; FAKE_STATUS=3 ${hooked} build --no-cache || status=$?
  [ "$status" = 3 ] || fail "build returned $status"
  [ "$(cat "$OUT")" = "$(printf 'before\nchelly build --no-cache\nafter')" ] || fail "build hooks"

  # build 以外では hook を走らせない。
  : >"$OUT"
  ${hooked} run || fail "run failed"
  [ "$(cat "$OUT")" = "chelly run" ] || fail "run hooks"

  # Ctrl-C で build を止めても、chelly に INT が届き、後の hook が走る。
  : >"$OUT"
  status=0
  SLEEP=1 ${util-linux}/bin/setsid -w bash -c '( sleep 0.5; kill -INT -- -$$ ) & exec ${hooked} build' || status=$?
  [ "$status" = 130 ] || fail "interrupted build returned $status"
  [ "$(cat "$OUT")" = "$(printf 'before\nchelly build\nchelly interrupted\nafter')" ] || fail "interrupted build hooks"

  # hook が無ければ build も素通しする。
  : >"$OUT"
  status=0; FAKE_STATUS=4 ${plain} build || status=$?
  [ "$status" = 4 ] || fail "plain build returned $status"
  [ "$(cat "$OUT")" = "chelly build" ] || fail "plain build"

  mkdir "$out"
''
