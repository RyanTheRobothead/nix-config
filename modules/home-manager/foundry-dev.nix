# foundry-dev: a development Foundry VTT instance per proj project, so module
# and system work is tested off production. See pkgs/foundry-dev/foundry_dev.py.
#
# `foundry-dev up` in a project runs the production container's image on
# localhost, with data in dataDir/<slug>, and bind-mounts each worktree under
# the project's repos/ that has a system.json or module.json. Dependencies the
# packages declare are installed from their manifests into the dev data.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.foundryDev;
  inherit (lib) mkOption mkEnableOption types;
  home = config.home.homeDirectory;
in
{
  options.programs.foundryDev = {
    enable = mkEnableOption "foundry-dev, development Foundry VTT instances for proj projects";

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ../../pkgs/foundry-dev { };
      defaultText = lib.literalExpression "pkgs.callPackage ../../pkgs/foundry-dev { }";
      description = "The foundry-dev package.";
    };

    prodContainer = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "neofoundryvtt";
      description = "Production container whose image dev instances run, so versions stay in step.";
    };

    image = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "felddy/foundryvtt:14";
      description = "Image to use when prodContainer is unset or not running.";
    };

    envFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Env file with FOUNDRY_USERNAME and FOUNDRY_PASSWORD (and optionally
        FOUNDRY_ADMIN_KEY or FOUNDRY_LICENSE_KEY). Only those keys are passed on.
      '';
    };

    prodData = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Production's data directory, only ever read: for `foundry-dev seed <world>`,
        and for manifest URLs of dependencies whose relationship entry lacks one.
      '';
    };

    dataDir = mkOption {
      type = types.str;
      default = "${config.xdg.dataHome}/foundry-dev";
      defaultText = lib.literalExpression ''"''${config.xdg.dataHome}/foundry-dev"'';
      description = "Per-project dev data directories live here.";
    };

    bindAddress = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = "Address dev instances listen on. Use the tailnet address to reach them from elsewhere.";
    };

    basePort = mkOption {
      type = types.port;
      default = 31000;
      description = "Each project gets a stable port in basePort..basePort+549.";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ cfg.package ];

    xdg.configFile."foundry-dev/config.json".text = builtins.toJSON {
      inherit (cfg)
        prodContainer
        image
        envFile
        prodData
        dataDir
        bindAddress
        basePort
        ;
      cacheDir = "${config.xdg.cacheHome}/foundry-dev";
    };

    programs.proj.agentInstructions.extraText = lib.mkAfter ''
      ## Foundry VTT modules and systems

      Never test against the production Foundry instance or edit its data directory. In a
      project whose worktrees hold a Foundry system or module (system.json / module.json):
      `foundry-dev up [--world <id>]` starts a dev instance with those worktrees mounted and
      prints its URL; `foundry-dev seed <world>` copies a production world in to test with;
      `foundry-dev logs`, `foundry-dev down`. Run the repo's watch/build script so CSS and
      packs are current; CSS, templates and lang hot-reload.
    '';
  };
}
