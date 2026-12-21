{
  config,
  lib,
  pkgs,
  ...
}:

# Enabling the module without `system.primaryUser` must fail with nix-darwin's
# primary-user assertion naming the option, not with an evaluation error.
let
  enabledWithoutPrimaryUser = import ../eval-config.nix {
    inherit lib;
    modules = [
      {
        nixpkgs.pkgs = pkgs;
        nixpkgs.source = pkgs.path;
        system.stateVersion = config.system.stateVersion;
        services.container.enable = true;
      }
    ];
  };

  failedAssertions = map (a: a.message) (
    lib.filter (a: !a.assertion) enabledWithoutPrimaryUser.config.assertions
  );

  namesOption = lib.any (
    m: lib.hasInfix "system.primaryUser" m && lib.hasInfix "services.container.enable" m
  ) failedAssertions;

  # `tryEval` catches the assertion `throw`; a type error would abort the
  # evaluation of this test instead.
  buildFails =
    !(builtins.tryEval enabledWithoutPrimaryUser.config.system.build.toplevel.drvPath).success;
in
{
  test = ''
    echo "checking that the primary-user assertion names services.container.enable" >&2
    test ${lib.boolToString namesOption} = true

    echo "checking that building the system fails" >&2
    test ${lib.boolToString buildFails} = true
  '';
}
