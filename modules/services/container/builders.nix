{
  config,
  lib,
  pkgs,
  ...
}:

let
  common = import ./common.nix { inherit config lib pkgs; };
  cfg = config.services.container;
  builderCfg = cfg."linux-builder";
  inherit (common)
    appSupport
    builderKeyDir
    runAs
    ;

  # The VM kernel is aarch64-linux on Apple silicon; x86_64-linux builds run
  # through Rosetta inside the same container. The image itself must stay
  # aarch64: since OpenSSH 10.4 sshd aborts when it cannot install its seccomp
  # filter, which an x86_64 sshd cannot do under Rosetta.
  linuxPkgs = import pkgs.path { system = "aarch64-linux"; };
  rosetta = lib.elem "x86_64-linux" builderCfg.systems;

  sshKeygen = "${pkgs.openssh}/bin/ssh-keygen";
  coreutils = "${pkgs.coreutils}/bin";
  bash = "${pkgs.bash}/bin/bash";

  # Generated per host, root-only.
  clientKey = "${builderKeyDir}/builder_ed25519";
  clientPubKey = "${clientKey}.pub";
  hostKey = "${builderKeyDir}/ssh_host_ed25519_key";
  hostPubKey = "${hostKey}.pub";
  knownHostsFile = "${builderKeyDir}/known_hosts";

  # Container name, image name, SSH alias and buildMachines host.
  name = "nix-builder";

  # Delivered to the guest through a directory bind mount. Never a single-file
  # mount: those fail intermittently (apple/container#1251).
  configMount = "/etc/nix-builder";
  guestConfigDir = "${appSupport}/builder/${name}";

  defaultImage = import ./builder-image.nix {
    inherit
      lib
      pkgs
      linuxPkgs
      name
      configMount
      ;
    extraNixConf =
      lib.optionalString rosetta ''
        extra-platforms = x86_64-linux
      ''
      + builderCfg.extraNixConf;
  };

  # Root never opens a path under the user's tree; root-only content is
  # streamed to the user over stdin.
  guestFileHelpers = ''
    # write_guest_file <root-readable src> <dest in the user's tree>
    # Writes dest as the user, 0600, atomically.
    write_guest_file() {
      ${runAs} ${bash} -c '
        umask 077
        tmp=$(${coreutils}/mktemp "$1.XXXXXX") || exit 1
        ${coreutils}/cat > "$tmp" && ${coreutils}/mv -f "$tmp" "$1"
      ' -- "$2" < "$1"
    }

    user_dir() {
      ${runAs} ${coreutils}/mkdir -p "$1"
      ${runAs} ${coreutils}/chmod 700 "$1"
    }
  '';

  builderKeyScript = ''
    install -d -m 700 -o root -g wheel "${builderKeyDir}"

    if [ ! -f "${clientKey}" ]; then
      echo "generating the linux-builder client key..."
      rm -f "${clientPubKey}"
      ${sshKeygen} -q -t ed25519 -N "" -C "linux-builder client" -f "${clientKey}"
    fi
    if [ ! -f "${hostKey}" ]; then
      echo "generating the linux-builder host key..."
      rm -f "${hostPubKey}"
      ${sshKeygen} -q -t ed25519 -N "" -C "linux-builder host" -f "${hostKey}"
    fi
    chmod 600 "${clientKey}" "${hostKey}"
    chmod 644 "${clientPubKey}" "${hostPubKey}"

    known_hosts_tmp=$(mktemp)
    printf '%s %s\n' ${name} "$(cat "${hostPubKey}")" > "$known_hosts_tmp"
    if ! cmp -s "$known_hosts_tmp" "${knownHostsFile}"; then
      install -o root -g wheel -m 644 "$known_hosts_tmp" "${knownHostsFile}"
    fi
    rm -f "$known_hosts_tmp"

    ${guestFileHelpers}
    user_dir ${lib.escapeShellArg "${appSupport}/builder"}
    user_dir ${lib.escapeShellArg guestConfigDir}

    authorized_tmp=$(mktemp)
    cat "${clientPubKey}" > "$authorized_tmp"
    ${lib.concatMapStrings (k: ''
      printf '%s\n' ${lib.escapeShellArg k} >> "$authorized_tmp"
    '') builderCfg.authorizedKeys}
    write_guest_file "$authorized_tmp" ${lib.escapeShellArg "${guestConfigDir}/authorized_keys"}
    rm -f "$authorized_tmp"

    write_guest_file "${hostKey}" ${lib.escapeShellArg "${guestConfigDir}/ssh_host_ed25519_key"}
  '';

  teardownScript = pkgs.writeShellScript "container-builder-teardown" ''
    echo "removing the linux-builder keys..."
    rm -rf "${builderKeyDir}"
    ${runAs} rm -rf "${appSupport}/builder"
  '';
in
{
  options.services.container."linux-builder" = {
    enable = lib.mkEnableOption "a Linux remote builder container" // {
      description = ''
        Whether to run a Linux remote builder in a container, the counterpart
        of {option}`nix.linux-builder` on Apple's `container` runtime.

        Nix reaches the builder over SSH on a published port, which needs Local
        Network permission for `container-runtime-linux`; see
        {option}`services.container.enable`.

        Builds run in the Nix sandbox as unprivileged build users. For that the
        container runs with `CAP_SYS_ADMIN` and without the runtime's masked
        and read-only paths under `/proc`, which affects only its own VM.

        The builder is ephemeral: it is recreated on every start, at login
        among others, so its Nix store holds only the image's contents and
        build inputs are fetched or copied again. This diverges from
        {option}`nix.linux-builder`, whose store persists unless
        {option}`nix.linux-builder.ephemeral` is set; a persistent store would be an
        improvement.
      '';
    };
    systems = lib.mkOption {
      type = lib.types.nonEmptyListOf (
        lib.types.enum [
          "aarch64-linux"
          "x86_64-linux"
        ]
      );
      default = [ "aarch64-linux" ];
      example = lib.literalExpression ''
        [
          "aarch64-linux"
          "x86_64-linux"
        ]
      '';
      description = ''
        System types the builder can execute derivations on. The builder is
        always an aarch64-linux container; `x86_64-linux` runs it with Rosetta
        (`container run --rosetta`) and requires Rosetta 2 on the host.

        `container` registers Rosetta with binfmt_misc without the `P`
        (preserve-argv[0]) flag.

        This sets the corresponding `nix.buildMachines.*.systems` option.
      '';
    };
    maxJobs = lib.mkOption {
      type = lib.types.ints.positive;
      default = builderCfg.cores;
      defaultText = lib.literalExpression "config.services.container.linux-builder.cores";
      description = ''
        The number of concurrent jobs the builder supports.

        This sets the corresponding `nix.buildMachines.*.maxJobs` option.
      '';
    };
    speedFactor = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = ''
        The relative speed of the builder. This is an arbitrary integer that
        indicates the speed of this builder, relative to other builders.
        Higher is faster.

        This sets the corresponding `nix.buildMachines.*.speedFactor` option.
      '';
    };
    supportedFeatures = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "benchmark"
        "big-parallel"
      ];
      description = ''
        A list of features supported by the builder. The builder will be
        ignored for derivations that require features not in this list. There
        is no `kvm`: the container cannot run nested virtual machines.

        This sets the corresponding `nix.buildMachines.*.supportedFeatures` option.
      '';
    };
    mandatoryFeatures = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = lib.literalExpression ''[ "big-parallel" ]'';
      description = ''
        A list of features mandatory for the builder. The builder will be
        ignored for derivations that don't require all features in this list.

        This sets the corresponding `nix.buildMachines.*.mandatoryFeatures` option.
      '';
    };
    cores = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4;
      description = "Number of CPUs to allocate to the builder container.";
    };
    memory = lib.mkOption {
      type = lib.types.str;
      default = "1024M";
      example = "8G";
      description = "Amount of memory to allocate to the builder container.";
    };
    sshPort = lib.mkOption {
      type = lib.types.port;
      default = 31022;
      description = "Port on 127.0.0.1 the builder container's SSH is published on.";
    };
    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Additional public keys allowed to log into the builder as root, on top
        of the client key. Applied without rebuilding the image.
      '';
    };
    extraNixConf = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = ''
        Extra lines appended to the guest's `/etc/nix/nix.conf`. Changing this
        changes the image, so the builder container is recreated on rebuild.
      '';
    };
    imagePackage = lib.mkOption {
      type = lib.types.package;
      default = defaultImage;
      defaultText = lib.literalMD "a `dockerTools.streamLayeredImage` built from nixpkgs";
      description = ''
        `dockerTools.streamLayeredImage` run as the builder. A replacement must
        be an aarch64-linux image that reads root's `authorized_keys` and
        `ssh_host_ed25519_key` from the `${configMount}` mount.
      '';
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.enable && builderCfg.enable) {
      assertions = [
        {
          assertion = config.nix.enable;
          message = "`services.container.linux-builder.enable` requires `nix.enable`";
        }
      ];

      services.container.images.${name} = builderCfg.imagePackage;

      services.container.containers.${name} = {
        image = "${builderCfg.imagePackage.imageName}:${builderCfg.imagePackage.imageTag}";
        autoStart = true;
        # The entrypoint reads authorized_keys only at start; a change must
        # restart the container.
        labels."nix-darwin.authorized-keys" = builtins.hashString "sha256" (
          lib.concatStringsSep "\n" builderCfg.authorizedKeys
        );
        extraArgs = lib.optional rosetta "--rosetta" ++ [
          # The Nix sandbox creates namespaces and mounts a fresh /proc, which
          # needs CAP_SYS_ADMIN and no masked or read-only paths under /proc.
          # Both only reach as far as the container's own VM. The path options
          # are experimental in container 1.5.0.
          "--cap-add"
          "CAP_SYS_ADMIN"
          "--masked-path"
          "NONE"
          "--read-only-path"
          "NONE"
          "--mount"
          "type=bind,source=${guestConfigDir},target=${configMount},readonly"
          "--publish"
          "127.0.0.1:${toString builderCfg.sshPort}:22"
          "--cpus"
          "${toString builderCfg.cores}"
          "--memory"
          "${toString builderCfg.memory}"
        ];
      };

      # SSH alias for buildMachines, which has no port field. HostKeyAlias keeps
      # the known_hosts entry stable across port changes.
      environment.etc."ssh/ssh_config.d/100-${name}.conf".text = ''
        Host ${name}
          HostName 127.0.0.1
          Port ${toString builderCfg.sshPort}
          User root
          IdentityFile ${clientKey}
          IdentitiesOnly yes
          HostKeyAlias ${name}
          UserKnownHostsFile ${knownHostsFile}
          StrictHostKeyChecking yes
      '';

      nix.buildMachines = [
        {
          hostName = name;
          protocol = "ssh-ng";
          sshUser = "root";
          sshKey = clientKey;
          inherit (builderCfg)
            systems
            maxJobs
            speedFactor
            supportedFeatures
            mandatoryFeatures
            ;
        }
      ];
      nix.distributedBuilds = true;
      nix.settings.builders-use-substitutes = true;

      system.activationScripts.extraActivation.text = lib.mkAfter builderKeyScript;

      # Run from this generation by the next one if that one has no builder;
      # see the teardown in default.nix.
      system.systemBuilderCommands = ''
        ln -s ${teardownScript} $out/container-builder-teardown
      '';
    })

    (lib.mkIf (cfg.enable && builderCfg.enable && rosetta) {
      system.checks.text = ''
        if ! /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null; then
          printf >&2 '\e[1;31merror: services.container.linux-builder.systems includes x86_64-linux, which requires Rosetta 2, aborting activation\e[0m\n'
          printf >&2 '\n'
          printf >&2 'Install it with:\n'
          printf >&2 '\n'
          printf >&2 '    softwareupdate --install-rosetta --agree-to-license\n'
          printf >&2 '\n'
          printf >&2 'or remove x86_64-linux from services.container.linux-builder.systems.\n'
          exit 2
        fi
      '';
    })
  ];
}
