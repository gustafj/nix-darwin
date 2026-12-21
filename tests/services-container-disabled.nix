{
  config,
  lib,
  pkgs,
  ...
}:

# With the module disabled, a generation contains nothing of the runtime; it
# only runs the teardown an earlier, enabled generation carries.
let
  container = builtins.unsafeDiscardStringContext pkgs.container.outPath;
  runsOldTeardown = lib.hasInfix ''"$containerOldSystem/$teardown"'' config.system.activationScripts.postActivation.text;
in
{
  system.primaryUser = "test-container-user";

  test = ''
    echo "checking that no container agents exist" >&2
    (! test -e ${config.out}/user/Library/LaunchAgents/org.nixos.container-runtime.plist)

    echo "checking that the generation carries no teardown of its own" >&2
    (! test -e ${config.out}/container-teardown)
    (! test -e ${config.out}/container-builder-teardown)

    echo "checking that activation does not refer to the container package" >&2
    (! grep -F -- '${container}' ${config.out}/activate)

    echo "checking that activation runs the teardown of the generation it replaces" >&2
    test ${lib.boolToString runsOldTeardown} = true
  '';
}
