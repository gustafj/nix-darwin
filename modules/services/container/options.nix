{
  lib,
  pkgs,
  ...
}:

let
  containerSubmodule = lib.types.submodule {
    options = {
      image = lib.mkOption {
        type = lib.types.str;
        description = ''
          Image to run, as `name:tag`. An image from
          {option}`services.container.images` is named by its `imageName` and
          `imageTag`; anything else is run, and if needed pulled, as given.
        '';
      };
      autoStart = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Run the container at login and keep it running, as a launchd user
          agent that replaces it with a fresh one on every start. When false,
          activation creates the container stopped; start it with
          `container start <name>`. A configuration change replaces it, which
          stops it if it is running.

          Either way the container's own filesystem does not outlive a
          replacement; keep data that must persist in `volumes`.
        '';
      };
      cmd = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Override the image CMD.";
      };
      env = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = ''
          Environment variables for the container. Not for secrets: values end
          up in the Nix store, in `container inspect` and in `ps` output.
        '';
      };
      volumes = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Volume mounts. Use host:container for bind mounts or name:container for named volumes. Every entry must contain a ':'.";
      };
      entrypoint = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Override the image entrypoint.";
      };
      user = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Run as this user (UID or UID:GID).";
      };
      workdir = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Override the working directory inside the container.";
      };
      labels = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "Container labels for metadata and filtering.";
      };
      extraArgs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Extra arguments passed to `container run`, or `container create` without `autoStart`.";
      };
    };
  };
in
{
  options.services.container = {
    enable = lib.mkEnableOption "Apple's `container` runtime for the primary user" // {
      description = ''
        Whether to enable Apple's `container` runtime for
        {option}`system.primaryUser`. Requires macOS 26 or later.

        The runtime and the `autoStart` containers are launchd user agents and
        start when the user logs in; on a headless Mac, enable automatic login
        for that user.

        Published ports (`--publish`), and with them the
        `services.container.linux-builder` builder, need Local Network
        permission for `container-runtime-linux`. macOS asks the first time a
        published port is used, which is easy to miss when containers start in
        the background. Without it, connections to a published port are reset
        and the container IPs report "No route to host". Enable it in System
        Settings → Privacy & Security → Local Network, then run
        `container stop <name>` for the affected containers; launchd starts
        `autoStart` containers again with the permission. The permission
        belongs to the executable, so it may have to be enabled again after
        `container` is updated.

        The output of the runtime agent and of each `autoStart` container goes
        to `~/Library/Logs/container-runtime.{log,err}` and
        `~/Library/Logs/container-<name>.{log,err}`.

        Disabling the module removes what it created: its containers and
        images, a pinned kernel and the `linux-builder` keys, and stops the
        runtime. Everything else stays in
        `~/Library/Application Support/com.apple.container`.
      '';
    };

    package = lib.mkPackageOption pkgs "container" { };

    containers = lib.mkOption {
      type = lib.types.attrsOf containerSubmodule;
      default = { };
      description = ''
        Containers to manage. They carry the label `managed-by=nix-darwin`;
        those removed from here are removed on activation, and containers
        without that label are never touched.
      '';
    };

    images = lib.mkOption {
      type = lib.types.attrsOf lib.types.package;
      default = { };
      description = ''
        Images to load into the runtime at activation. Each value is a
        `pkgs.dockerTools.streamLayeredImage` (or `buildLayeredImage`) output,
        whose `imageName` and `imageTag` name it for `containers.<name>.image`.

        In the runtime, an image is named
        `nix-darwin.invalid/<imageName>:<hash>`, where `<hash>` is the start
        of its store path hash, and also `nix-darwin.invalid/<imageName>:<imageTag>`
        (`latest` when `dockerTools` chose the tag), which is the name to use
        with `container run` by hand. Images under `nix-darwin.invalid/` belong
        to this module: on activation, those not declared here are removed.
      '';
    };

    kernel = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            url = lib.mkOption {
              type = lib.types.str;
              description = "URL of the kata-containers release archive containing the kernel.";
            };
            digest = lib.mkOption {
              type = lib.types.strMatching "sha256:[0-9a-f]{64}";
              description = "sha256 digest of the archive, as `sha256:<hex>`.";
            };
            binaryPath = lib.mkOption {
              type = lib.types.str;
              default = "opt/kata/share/kata-containers/vmlinux.container";
              description = ''
                Path of the kernel inside the archive. The default is kata's
                standard container kernel.
              '';
            };
          };
        }
      );
      default = null;
      example = lib.literalExpression ''
        {
          url = "https://github.com/kata-containers/kata-containers/releases/download/3.32.0/kata-static-3.32.0-arm64.tar.zst";
          digest = "sha256:8736c054d9223974735394f822000823baef509e1c33405ec798240fa9b6e4b5";
          binaryPath = "opt/kata/share/kata-containers/vmlinux-6.18.35-197-debug";
        }
      '';
      description = ''
        Kernel for the container VMs. The fields are those `container system
        property list` shows for the recommended kernel.

        When `null`, activation installs the kernel the installed `container`
        recommends (`container system kernel set --recommended`), downloading
        it from GitHub, and installs it again when the file name in the
        recommendation changes, as it does when a `container` update brings a
        new kernel. A recommendation with an unchanged file name is not
        noticed; `container system kernel set --recommended --force` installs
        it by hand. A kernel set by hand is replaced. If the download fails, an
        existing kernel stays and the next activation tries again; without a
        kernel, containers cannot start.

        Otherwise the kernel is fetched and extracted by Nix and set as the
        default kernel, without network access at activation.
      '';
    };

  };
}
