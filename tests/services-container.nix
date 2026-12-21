{
  config,
  lib,
  pkgs,
  ...
}:

let
  agents = "${config.out}/user/Library/LaunchAgents";
  scripts = config.system.activationScripts;

  # Setup must run after the activation checks (so a failed check or
  # `darwin-rebuild check` changes nothing) and before userLaunchd loads the
  # agents; extraActivation is the slot between the two.
  startsRuntime = lib.hasInfix "system start --disable-kernel-install";
  setupAfterChecks =
    startsRuntime scripts.extraActivation.text
    && !startsRuntime scripts.preActivation.text
    && lib.hasInfix "kernels/default.kernel-arm64" scripts.extraActivation.text;
  reconcileLast = lib.hasInfix "reconciling containers" scripts.postActivation.text;
  cleansImages =
    let
      parts = lib.splitString "reconciling containers" scripts.postActivation.text;
    in
    lib.length parts == 2 && lib.hasInfix "removing container image" (lib.elemAt parts 1);
  createsIdle =
    let
      parts = lib.splitString "reconciling containers" scripts.postActivation.text;
    in
    lib.length parts == 2
    && lib.hasInfix "create --name idle --label 'managed-by=nix-darwin' --label 'nix-darwin.config=" (
      lib.head parts
    );
  checksMacOS = lib.hasInfix "requires macOS 26 or later" config.system.checks.text;

  # Stand-ins for dockerTools images: only the store path and the two
  # attributes are used at evaluation.
  fakeImage =
    name: tag:
    pkgs.writeText "${name}-image" ""
    // {
      imageName = name;
      imageTag = tag;
    };
  appImage = fakeImage "app" "1.2";
  # dockerTools' default tag is a store path hash.
  hashedImage = fakeImage "hashed" "0123456789abcdfghijklmnpqrsvwxyz";
  runtimeRef =
    img:
    "nix-darwin.invalid/${img.imageName}:${
      builtins.substring 0 9 (baseNameOf (builtins.unsafeDiscardStringContext (toString img)))
    }";
  tagsAlias =
    img: alias:
    lib.hasInfix "image tag ${runtimeRef img} nix-darwin.invalid/${img.imageName}:${alias}" scripts.extraActivation.text;
in
{
  system.primaryUser = "test-container-user";

  services.container = {
    enable = true;
    images = {
      app = appImage;
      hashed = hashedImage;
    };
    containers.app = {
      image = "app:1.2";
      autoStart = true;
    };
    containers.hashed = {
      image = "hashed:${hashedImage.imageTag}";
      autoStart = true;
    };
    containers.idle = {
      image = "nginx:alpine";
    };
    containers.web = {
      image = "nginx:alpine";
      autoStart = true;
      extraArgs = [
        "--publish"
        "8080:80"
      ];
    };
  };

  test = ''
    PATH=${
      lib.makeBinPath [
        pkgs.xcbuild
        pkgs.jq
      ]
    }:$PATH

    echo "checking the runtime agent" >&2
    plutil -convert json -o runtime.json ${agents}/org.nixos.container-runtime.plist
    <runtime.json jq -e '.Label == "org.nixos.container-runtime"'
    <runtime.json jq -e '.RunAtLoad == true'
    <runtime.json jq -e '.KeepAlive.SuccessfulExit == false'

    echo "checking the container agent" >&2
    plutil -convert json -o web.json ${agents}/org.nixos.container-web.plist
    <web.json jq -e '.Label == "org.nixos.container-web"'
    <web.json jq -e '.RunAtLoad == false'
    <web.json jq -e '.KeepAlive.OtherJobEnabled["com.apple.container.apiserver"] == true'

    echo "checking that a container without autoStart is created, without an agent" >&2
    (! test -e ${agents}/org.nixos.container-idle.plist)
    test ${lib.boolToString createsIdle} = true

    echo "checking that macOS 26 is required" >&2
    test ${lib.boolToString checksMacOS} = true

    echo "checking that setup runs in extraActivation, after the checks" >&2
    test ${lib.boolToString setupAfterChecks} = true

    echo "checking that reconciliation runs in postActivation" >&2
    test ${lib.boolToString reconcileLast} = true

    echo "checking that containers run images from services.container.images under nix-darwin.invalid/" >&2
    grep -Fw -- '${runtimeRef appImage}' ${config.launchd.user.agents.container-app.command}
    grep -Fw -- '${runtimeRef hashedImage}' ${config.launchd.user.agents.container-hashed.command}

    echo "checking that other images are run as given" >&2
    grep -Fw -- 'nginx:alpine' ${config.launchd.user.agents.container-web.command}
    (! grep -F -- 'nix-darwin.invalid' ${config.launchd.user.agents.container-web.command})

    echo "checking the names for use by hand: the image's tag, or latest for a hash tag" >&2
    test ${lib.boolToString (tagsAlias appImage "1.2")} = true
    test ${lib.boolToString (tagsAlias hashedImage "latest")} = true

    echo "checking that undeclared images are removed after the containers are reconciled" >&2
    test ${lib.boolToString cleansImages} = true

    echo "checking that the generation carries its teardown" >&2
    test -x ${config.out}/container-teardown
    grep -F -- '${lib.getExe config.services.container.package} system stop' ${config.out}/container-teardown

    echo "checking that activation reaches the runtime as the primary user" >&2
    grep -F 'launchctl asuser "$(id -u -- test-container-user)" sudo --user=test-container-user -- ${lib.getExe config.services.container.package} system start --disable-kernel-install' ${config.out}/activate
  '';
}
