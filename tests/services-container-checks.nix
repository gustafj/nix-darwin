{
  config,
  lib,
  pkgs,
  ...
}:

# The Rosetta check only applies when the builder runs x86_64-linux, the macOS check
# honours `system.checks.verifyMacOSVersion`, only a generation with the builder
# carries the builder teardown, and the kernel is either the recommended one or
# a pin. Evaluated without building, so the builder images
# and kernels are not needed.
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
  carriesBuilderTeardown =
    module:
    lib.hasInfix "container-builder-teardown" (evalWith module).config.system.systemBuilderCommands;
  activationFor = module: (evalWith module).config.system.activationScripts.extraActivation.text;

  rosetta = "requires Rosetta 2";
  macOS = "services.container requires macOS 26 or later";

  builderFor =
    systems:
    checksFor {
      services.container.linux-builder = {
        enable = true;
        inherit systems;
      };
    };
  x86_64 = builderFor [
    "aarch64-linux"
    "x86_64-linux"
  ];
  aarch64 = builderFor [ "aarch64-linux" ];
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
    echo "checking the Rosetta check when the builder runs x86_64-linux" >&2
    test ${lib.boolToString (lib.hasInfix rosetta x86_64)} = true

    echo "checking no Rosetta check when the builder runs only aarch64-linux" >&2
    test ${lib.boolToString (!lib.hasInfix rosetta aarch64)} = true

    echo "checking that verifyMacOSVersion = false drops the macOS check" >&2
    test ${
      lib.boolToString (lib.hasInfix macOS defaultChecks && !lib.hasInfix macOS noMacOSCheck)
    } = true

    echo "checking that only a generation with the builder carries its teardown" >&2
    test ${
      lib.boolToString (
        carriesBuilderTeardown { services.container.linux-builder.enable = true; }
        && !carriesBuilderTeardown { }
      )
    } = true

    echo "checking that the recommended kernel is installed by default" >&2
    test ${
      lib.boolToString (installsRecommended defaultKernel && !linksStoreKernel defaultKernel)
    } = true

    echo "checking that a pinned kernel is linked from the store instead" >&2
    test ${lib.boolToString (linksStoreKernel pinnedKernel && !installsRecommended pinnedKernel)} = true
  '';
}
