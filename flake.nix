{
  description = "Nix configs for my various NixOS and HomeManager-powered machines";

  inputs = {
    # Nixpkgs
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";
    # nixpkgs-legacy.url = "github:nixos/nixpkgs/nixos-23.11";
    # You can access packages and modules from different nixpkgs revs
    # at the same time. Here's an working example:
    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixos-unstable";
    # Also see the 'unstable-packages' overlay at 'overlays/default.nix'.
    # claude-code alone, so its security fixes land within a day rather than
    # with the weekly lock refresh. The rev is spelled out because Renovate
    # only offers digest updates for inputs whose URL names one; renovate.json
    # bumps it daily.
    nixpkgs-claude-code.url = "git+https://github.com/NixOS/nixpkgs?shallow=1&ref=nixos-unstable&rev=0a961f2ba865a8881a7689536f72d7a37a9b0c9b";

    # Home manager
    home-manager.url = "github:nix-community/home-manager/release-26.11";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";

    vscode-server.url = "github:nix-community/nixos-vscode-server";
    # TODO: Add any other flake you might need
    # hardware.url = "github:nixos/nixos-hardware";

    # Shameless plug: looking for a way to nixify your themes and make
    # everything match nicely? Try nix-colors!
    # nix-colors.url = "github:misterio77/nix-colors";

    # sops-nix
    sops-nix.url = "github:Mic92/sops-nix";

    # Declarative partitioning, used by nixos-anywhere (hosts/*/disko.nix)
    disko.url = "github:nix-community/disko";
    disko.inputs.nixpkgs.follows = "nixpkgs";

    # nix-flatpak
    nix-flatpak.url = "github:gmodena/nix-flatpak";

    # plasma-manager: declarative KDE Plasma configuration
    plasma-manager.url = "github:nix-community/plasma-manager";
    plasma-manager.inputs.nixpkgs.follows = "nixpkgs";
    plasma-manager.inputs.home-manager.follows = "home-manager";

    # Hex, local voice dictation (home-manager/hex.nix). A release tag: its
    # default branch is development. Renovate can't bump it, and Hex's own
    # updater is off under Nix: change the tag by hand, then
    # `just update-input hex`.
    hex.url = "github:anomalyco/hex/v3.9.1";
    hex.inputs.nixpkgs.follows = "nixpkgs";
    hex.inputs.home-manager.follows = "home-manager";

    # Discord bot for scheduling game nights (modules/nixos/schedule-bot.nix)
    schedule-bot.url = "github:RyanTheRobothead/schedule_bot";
    schedule-bot.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-unstable,
      home-manager,
      sops-nix,
      disko,
      vscode-server,
      nix-flatpak,
      plasma-manager,
      ...
    }@inputs:
    let
      inherit (self) outputs;
      # Supported systems for your flake packages, shell, etc.
      systems = [
        "aarch64-linux"
        "i686-linux"
        "x86_64-linux"
      ];
      # This is a function that generates an attribute by calling a function you
      # pass to it, with each system as an argument
      forAllSystems = nixpkgs.lib.genAttrs systems;
      # Helper function to create nixpkgs-unstable with unfree packages allowed
      mkUnstablePkgs =
        system:
        import nixpkgs-unstable {
          inherit system;
          config = {
            allowUnfree = true;
            allowUnfreePredicate = _: true;
          };
        };
    in
    {
      # Your custom packages
      # Accessible through 'nix build', 'nix shell', etc
      packages = forAllSystems (system: import ./pkgs nixpkgs.legacyPackages.${system});
      # Formatter for your nix files, available through 'nix fmt'
      # Other options beside 'alejandra' include 'nixpkgs-fmt'
      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt-tree);
      # Tools for managing public DNS (dns/), pinned by flake.lock
      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          dns = pkgs.mkShell {
            packages = with pkgs; [
              dnscontrol
              dnsutils
              jq
            ];
          };
        }
      );

      # VM tests: minutes each, and they need KVM, so neither CI nor `nix
      # flake check` runs them. `nix build -L .#tests.<name>`
      legacyPackages.x86_64-linux.tests = nixpkgs.lib.genAttrs [
        "aegis-data"
        "upgrade-health"
      ] (name: nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest (./tests + "/${name}.nix"));

      # Your custom packages and modifications, exported as overlays
      overlays = import ./overlays { inherit inputs; };
      # Reusable nixos modules you might want to export
      # These are usually stuff you would upstream into nixpkgs
      #nixosModules = import ./modules/nixos;
      # Reusable home-manager modules you might want to export
      # These are usually stuff you would upstream into home-manager
      #homeManagerModules = import ./modules/home-manager;

      # NixOS configuration entrypoint
      # Available through 'nixos-rebuild --flake .#your-hostname'
      nixosConfigurations = {
        aegis =
          let
            system = "x86_64-linux";
            nixpkgsUnstableWithUnfree = mkUnstablePkgs system;
          in
          nixpkgs.lib.nixosSystem {
            specialArgs = {
              inherit inputs outputs;
              nixpkgs-unstable = nixpkgsUnstableWithUnfree;
            };
            modules = [
              # > Our main nixos configuration file <
              ./nixos/aegis.nix
              home-manager.nixosModules.home-manager
              (
                { config, pkgs, ... }:
                {
                  home-manager.useUserPackages = true;
                  home-manager.extraSpecialArgs = {
                    nixpkgs-unstable = nixpkgsUnstableWithUnfree;
                    inherit inputs outputs;
                  };
                  home-manager.sharedModules = [
                    plasma-manager.homeModules.plasma-manager
                  ];
                  home-manager.users.luckierdodge = {
                    imports = [
                      ./home-manager/home.nix
                      ./home-manager/kde.nix
                      ./home-manager/hex.nix
                    ];
                  };
                }
              )
              nix-flatpak.nixosModules.nix-flatpak
              sops-nix.nixosModules.sops
              vscode-server.nixosModules.default
              (
                { config, pkgs, ... }:
                {
                  services.vscode-server.enable = true;
                }
              )
            ];
          };

        # Throwaway Linode for rehearsing just provision
        nervousenergy = nixpkgs.lib.nixosSystem {
          modules = [
            { nixpkgs.hostPlatform = "x86_64-linux"; }
            ./hosts/nervousenergy
            disko.nixosModules.disko
          ];
        };

        # Linode VPS, installed with nixos-anywhere (just provision)
        sleeperservice = nixpkgs.lib.nixosSystem {
          specialArgs = { inherit inputs outputs; };
          modules = [
            { nixpkgs.hostPlatform = "x86_64-linux"; }
            ./hosts/sleeperservice
            disko.nixosModules.disko
            sops-nix.nixosModules.sops
            home-manager.nixosModules.home-manager
            {
              # The shell and dotfiles only; toolchains and agents stay off
              # the internet-facing host (home-manager/home.nix)
              home-manager.useGlobalPkgs = true;
              home-manager.useUserPackages = true;
              home-manager.users.luckierdodge = {
                imports = [ ./home-manager/core.nix ];
                home.stateVersion = "26.05";
                local.headless = true;
              };
            }
          ];
        };
      };

      # Standalone home-manager configuration entrypoint
      # Available through 'home-manager --flake .#your-username@your-hostname'
      homeConfigurations = {
        "luckierdodge@cerberus" =
          let
            system = "x86_64-linux";
            nixpkgsUnstableWithUnfree = mkUnstablePkgs system;
          in
          home-manager.lib.homeManagerConfiguration {
            pkgs = nixpkgs.legacyPackages.${system};
            extraSpecialArgs = {
              inherit inputs outputs;
              nixpkgs-unstable = nixpkgsUnstableWithUnfree;
            };
            # The shell and dotfiles only, as on SleeperService: cerberus has
            # 2 GiB of RAM and the workstation profile (home-manager/home.nix)
            # is a 10 GiB closure that OOMs the evaluation
            modules = [
              ./home-manager/core.nix
              ./home-manager/cerberus.nix
            ];
          };
      };
    };
}
