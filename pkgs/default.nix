# Custom packages, that can be defined similarly to ones from nixpkgs
# You can build them using 'nix build .#example'
pkgs: {
  argoProxy = pkgs.callPackage ./argo-proxy { };
  projTool = pkgs.callPackage ./proj { };
  foundry-dev = pkgs.callPackage ./foundry-dev { };
}
