{
  config,
  lib,
  pkgs,
  ...
}:

# The macOS check honours `system.checks.verifyMacOSVersion`, and the kernel is
# either the recommended one or a pin. Evaluated without building, so the
# kernels are not needed.
let
  evalWith =
    module:
    import ../eval-config.nix {
      inherit lib;
      modules = [
        {
          nixpkgs.pkgs = pkgs;
          nixpkgs.source = pkgs.path;
          system.stateVersion = config.system.stateVersion;
          system.primaryUser = "test-container-user";
          services.container.enable = true;
        }
        module
      ];
    };
  checksFor = module: (evalWith module).config.system.checks.text;
  activationFor = module: (evalWith module).config.system.activationScripts.extraActivation.text;

  macOS = "services.container requires macOS 26 or later";

  defaultChecks = checksFor { };
  noMacOSCheck = checksFor { system.checks.verifyMacOSVersion = false; };

  installsRecommended = lib.hasInfix "system kernel set --recommended --force";
  linksStoreKernel = lib.hasInfix "-container-kernel-vmlinux.container\" \"";
  defaultKernel = activationFor { };
  pinnedKernel = activationFor {
    services.container.kernel = {
      url = "https://example.invalid/kata-static-arm64.tar.zst";
      digest = "sha256:${lib.fixedWidthString 64 "0" ""}";
    };
  };
in
{
  test = ''
    echo "checking that verifyMacOSVersion = false drops the macOS check" >&2
    test ${
      lib.boolToString (lib.hasInfix macOS defaultChecks && !lib.hasInfix macOS noMacOSCheck)
    } = true

    echo "checking that the recommended kernel is installed by default" >&2
    test ${
      lib.boolToString (installsRecommended defaultKernel && !linksStoreKernel defaultKernel)
    } = true

    echo "checking that a pinned kernel is linked from the store instead" >&2
    test ${lib.boolToString (linksStoreKernel pinnedKernel && !installsRecommended pinnedKernel)} = true
  '';
}
