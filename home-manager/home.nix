# This is your home-manager configuration file
# Use this to configure your home environment (it replaces ~/.config/nixpkgs/home.nix)
{
  inputs,
  outputs,
  lib,
  config,
  pkgs,
  nixpkgs-unstable,
  ...
}:
let
  # Bumped daily by Renovate, apart from the weekly nixpkgs-unstable refresh
  claude-code-pkgs = import inputs.nixpkgs-claude-code {
    inherit (pkgs.stdenv.hostPlatform) system;
    config.allowUnfree = true;
  };
in
{
  # You can import other home-manager modules here
  imports = [
    # If you want to use modules your own flake exports (from modules/home-manager):
    # outputs.homeManagerModules.example

    # Or modules exported from other flakes (such as nix-colors):
    # inputs.nix-colors.homeManagerModules.default

    # You can also split up your configuration and import pieces of it here:
    # The shell, editors and dotfiles; servers get only this
    ./core.nix
    # Projects in ~/projects, code in worktrees of ~/repos (see the module)
    ../modules/home-manager/proj.nix
    ../modules/home-manager/foundry-dev.nix
  ];

  # Dev Foundry instances for module/system work; production only reads.
  programs.foundryDev = {
    enable = true;
    prodContainer = "neofoundryvtt";
    image = "felddy/foundryvtt:14";
    envFile = "${config.home.homeDirectory}/repos/dockerfiles/aegis/neofoundryvtt.env";
    prodData = "${config.home.homeDirectory}/aegis-data/neofoundryvtt/data";
  };

  programs.proj = {
    enable = true;
    # ~/projects goes to the private RyanTheRobothead/projects (Forgejo later).
    push = true;
    # New worktrees get the main checkout's untracked local files, and its
    # .envrc allowed if it is the same file the main checkout already has.
    defaultSetup = ''
      if [ -n "$PROJ_MAIN_CHECKOUT" ]; then
        for f in .env .env.local CLAUDE.local.md .claude/settings.local.json; do
          if [ -e "$PROJ_MAIN_CHECKOUT/$f" ] && [ ! -e "$f" ]; then
            mkdir -p "$(dirname "$f")"
            cp -a "$PROJ_MAIN_CHECKOUT/$f" "$f"
            # Keep the copy from counting as uncommitted work.
            git check-ignore -q "$f" || echo "/$f" >>"$(git rev-parse --git-common-dir)/info/exclude"
          fi
        done
        if [ -f .envrc ] && cmp -s .envrc "$PROJ_MAIN_CHECKOUT/.envrc"; then
          ${pkgs.direnv}/bin/direnv allow . || true
        fi
      fi
    '';
    # Foundry packages: built CSS and compendium packs are gitignored, and a dev
    # instance loads them from the worktree.
    setupHooks = {
      characters-without-number = "PATH=${pkgs.nodejs}/bin:$PATH; npm ci && npm run build && npm run pack";
      swnr = "PATH=${pkgs.nodejs}/bin:$PATH; npm ci && npm run build && npm run pack-compendium";
    };
  };

  nixpkgs = {
    # You can add overlays here
    overlays = [
      # Add overlays your own flake exports (from overlays and pkgs dir):
      outputs.overlays.additions
      outputs.overlays.modifications
      #outputs.overlays.unstable-packages

      # You can also add overlays exported from other flakes:
      # neovim-nightly-overlay.overlays.default

      # Or define it inline, for example:
      # (final: prev: {
      #   hi = final.hello.overrideAttrs (oldAttrs: {
      #     patches = [ ./change-hello-to-hi.patch ];
      #   });
      # })
    ];
    # Configure your nixpkgs instance
    config = {
      # Disable if you don't want unfree packages
      allowUnfree = true;
      # Workaround for https://github.com/nix-community/home-manager/issues/2942
      allowUnfreePredicate = _: true;
    };
  };

  # Toolchains, databases and agents: workstations only
  # programs.neovim.enable = true;
  home.packages = with pkgs; [
    gh
    redis
    pre-commit
    act
    lazydocker
    nixfmt-tree
    nixfmt
    haskellPackages.cabal-install
    ghc
    # claude-code; the only claude on PATH, so nothing user-writable can stand in for it
    claude-code-pkgs.claude-code
    nixpkgs-unstable.opencode
    nixpkgs-unstable.opencode-desktop
    nodejs
    yarn
    mongodb-tools
    postgresql
    mosh

    nix-search-cli
    cargo
    gcc
    nixpkgs-unstable.beads
    devbox
    direnv
    nix-direnv
  ];

  # https://nixos.wiki/wiki/FAQ/When_do_I_update_stateVersion
  home.stateVersion = "23.05";

  # Workstation dotfiles; the rest are in core.nix
  home.file = {
    ".config/alacritty/alacritty.toml".source = ./dotfiles/alacritty.toml;
    ".config/alacritty/themes/themes/everforest_dark.toml".source = ./dotfiles/everforest_dark.toml;
    ".config/opencode/opencode.json".source = ./dotfiles/opencode.json;
    ".config/opencode/agents/advisor.md".source = ./dotfiles/opencode/agents/advisor.md;
    ".sops.yaml".source = ./dotfiles/.sops.yaml;
  };
}
