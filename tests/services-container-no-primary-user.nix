{ config, ... }:

# The module is in the module list, so every configuration evaluates it.
# Without `system.primaryUser` and with the module disabled it must add no
# agents and no teardown.
{
  test = ''
    echo "checking that no container agents exist" >&2
    (! test -e ${config.out}/user/Library/LaunchAgents/org.nixos.container-runtime.plist)

    echo "checking that the generation carries no teardown" >&2
    (! test -e ${config.out}/container-teardown)
    (! test -e ${config.out}/container-builder-teardown)
  '';
}
