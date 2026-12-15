# proj: projects in ~/projects whose code lives in git worktrees of ~/repos.
# Configured by modules/home-manager/proj.nix; see that file for the layout.
{
  lib,
  stdenvNoCC,
  python3,
  git,
  makeWrapper,
}:
let
  python = python3.withPackages (ps: [ ps.ruamel-yaml ]);
in
stdenvNoCC.mkDerivation {
  pname = "proj";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./proj.py
      ./test.sh
    ];
  };

  nativeBuildInputs = [ makeWrapper ];
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 proj.py $out/libexec/proj/proj.py
    # git is a fallback: the user's own git (and its config) comes first.
    makeWrapper ${python.interpreter} $out/bin/proj \
      --add-flags $out/libexec/proj/proj.py \
      --suffix PATH : ${lib.makeBinPath [ git ]}
    runHook postInstall
  '';

  doInstallCheck = true;
  nativeInstallCheckInputs = [
    git
    python
  ];
  installCheckPhase = ''
    runHook preInstallCheck
    bash ./test.sh $out/bin/proj
    runHook postInstallCheck
  '';

  meta = {
    description = "Projects in ~/projects whose code lives in git worktrees of ~/repos";
    mainProgram = "proj";
    platforms = lib.platforms.unix;
  };
}
