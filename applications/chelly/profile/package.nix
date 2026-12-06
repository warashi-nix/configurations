{
  lib,
  stdenvNoCC,
  bash,
  makeWrapper,
  python3,
  # chelly の設定の additional_mounts。CHELLY_ADDITIONAL_MOUNTS は設定を置き換えるので、
  # profile の mount を足すときはこれに続ける。
  additionalMounts ? [ ],
  # web profile で image の managed settings に重ねるファイルの、chelly の VM から見える path。
  webSettings,
  # profile を選んだ後に呼ぶ入口。
  next,
}:
stdenvNoCC.mkDerivation {
  pname = "chelly-profile";
  version = "0.1.0";

  src = ./.;

  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [
    bash
    python3
  ];

  doCheck = true;

  checkPhase = ''
    runHook preCheck
    export TEST_TMPDIR="$TMPDIR/tests"
    mkdir -p "$TEST_TMPDIR"
    export CHELLY_DOCKERFILE=${../Dockerfile}
    ${python3}/bin/python3 -m unittest discover -s tests -v
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 profile.sh "$out/libexec/chelly-profile/profile.sh"
    makeWrapper ${bash}/bin/bash "$out/bin/chelly-profile" \
      --add-flags "$out/libexec/chelly-profile/profile.sh" \
      --set CHELLY_PROFILE_MOUNTS ${lib.escapeShellArg (lib.concatStringsSep "," additionalMounts)} \
      --set CHELLY_PROFILE_WEB_SETTINGS ${lib.escapeShellArg webSettings} \
      --set CHELLY_PROFILE_NEXT ${lib.escapeShellArg next}
    runHook postInstall
  '';

  meta = {
    description = "Start chelly with the settings of the chosen agent profile";
    mainProgram = "chelly-profile";
    platforms = lib.platforms.all;
  };
}
