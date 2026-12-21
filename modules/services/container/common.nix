{
  config,
  lib,
  pkgs,
  ...
}:

let
  user = config.system.primaryUser;
in
{
  inherit user;

  # The user's GUI launchd session when there is one, otherwise the background
  # session: the same domain nix-darwin loads the user agents into, so the
  # apiserver they register is the one activation talks to.
  runAs = ''launchctl asuser "$(id -u -- ${lib.escapeShellArg user})" sudo --user=${lib.escapeShellArg user} --'';

  appSupport = "${config.system.primaryUserHome}/Library/Application Support/com.apple.container";

  # Root-owned 0700: generated client key, guest host key and known_hosts.
  builderKeyDir = "/etc/nix/container-builder";
}
