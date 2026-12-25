# Passwordless sudo for a short list of commands per host, so an agent (which
# runs as luckierdodge) can check disks, sockets and backups, and start a few
# fixed jobs, without the copy-paste-into-another-terminal dance.
#
# The agent can run anything here without asking: Claude Code's ask rule on
# sudo is a prompt in front, not a boundary (a script the agent writes can call
# sudo too, and it doesn't see `ssh host sudo ...`). So every entry must be
# safe to run unsupervised:
# - Either read-only, and never able to start a shell, pager or editor; or
#   `systemctl start` of a unit that takes nothing from its caller, so what
#   it runs changes only through a merge to main.
# - Exact arguments. sudoers matches an entry with arguments only against
#   exactly those arguments; a wildcard would also match spaces, letting the
#   agent append flags, so there are none here.
# - Nothing that takes a flake, path or config to act on (nixos-rebuild,
#   systemctl edit, mount, tee): those are root by another name.
# - No script that finds commands through its caller's PATH, which sudo keeps
#   here (NixOS sets no secure_path): a fake `systemctl` would run as root.
#   That rules out backupctl; start the restic unit instead.
# Anything else, including every other change to the system, still needs a
# password.
{
  lib,
  config,
  ...
}:
let
  cfg = config.local.agentSudo;
in
{
  options.local.agentSudo.commands = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "systemctl start restic-backups-backblaze.service" ];
    description = ''
      Commands luckierdodge may run as root without a password, each a program
      in the system path and its exact arguments.
    '';
  };

  config = {
    assertions = map (command: {
      # An entry without arguments would allow any
      assertion = builtins.match "[a-z0-9-]+( [A-Za-z0-9@/._-]+)+" command != null;
      message = "local.agentSudo.commands: \"${command}\" needs exact arguments, without characters special to sudoers.";
    }) cfg.commands;

    security.sudo.extraRules = [
      {
        users = [ "luckierdodge" ];
        runAs = "root";
        commands = map (command: {
          command = "/run/current-system/sw/bin/${command}";
          options = [ "NOPASSWD" ];
        }) cfg.commands;
      }
    ];
  };
}
