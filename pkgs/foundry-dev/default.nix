# foundry-dev: a development Foundry VTT container per proj project.
# Configured by modules/home-manager/foundry-dev.nix.
{
  lib,
  stdenvNoCC,
  python3,
  makeWrapper,
}:
stdenvNoCC.mkDerivation {
  pname = "foundry-dev";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = ./foundry_dev.py;
  };

  nativeBuildInputs = [ makeWrapper ];
  dontBuild = true;

  # docker and proj come from the user's PATH.
  installPhase = ''
    runHook preInstall
    install -Dm755 foundry_dev.py $out/libexec/foundry-dev/foundry_dev.py
    makeWrapper ${python3.interpreter} $out/bin/foundry-dev \
      --add-flags $out/libexec/foundry-dev/foundry_dev.py
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    $out/bin/foundry-dev --help >/dev/null
    $out/bin/foundry-dev up --help >/dev/null
  '';

  meta = {
    description = "Development Foundry VTT instances for proj projects";
    mainProgram = "foundry-dev";
    platforms = lib.platforms.linux;
  };
}
