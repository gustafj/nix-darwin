{
  config,
  lib,
  pkgs,
  ...
}:

let
  common = import ./common.nix { inherit config lib pkgs; };
  cfg = config.services.container;
  inherit (common)
    appSupport
    runAs
    user
    ;
  bin = lib.getExe cfg.package;
  jq = "${pkgs.jq}/bin/jq";
  skopeo = "${pkgs.skopeo}/bin/skopeo";
  userArg = lib.escapeShellArg user;
  logDir = "${config.system.primaryUserHome}/Library/Logs";

  # Images from `images` are loaded under a reserved registry host, so they
  # never collide with images pulled or built by hand, and a missing one fails
  # to pull instead of resolving to Docker Hub (.invalid never resolves, RFC
  # 2606). The tag is the start of the image's store path hash: an image that
  # exists under that name is current, and a changed image gets a new name, so
  # no state is kept outside the runtime. A second name carries the image's own
  # tag (or `latest` for dockerTools' default hash tag) for use by hand.
  imagePrefix = "nix-darwin.invalid";
  resolvedImages = lib.mapAttrs (
    _: img:
    let
      name = "${imagePrefix}/${img.imageName}";
      hashTag = builtins.match "[0-9a-df-np-sv-z]{32}" img.imageTag != null;
    in
    {
      image = img;
      userRef = "${img.imageName}:${img.imageTag}";
      ref = "${name}:${builtins.substring 0 9 (baseNameOf (toString img))}";
      alias = "${name}:${if hashTag then "latest" else img.imageTag}";
    }
  ) cfg.images;

  # `containers.<name>.image` names images from `images` by imageName:imageTag.
  imageRefs = lib.mapAttrs' (_: r: lib.nameValuePair r.userRef r.ref) resolvedImages;
  declaredImageRefs = lib.concatMap (r: [
    r.ref
    r.alias
  ]) (lib.attrValues resolvedImages);

  # Root-owned; /run is cleared at boot.
  imageStageDir = "/run/org.nixos.container";

  # Runs the body once per image under imagePrefix, with the name in $ref.
  forEachManagedImage = body: ''
    for ref in $(${runAs} ${bin} image ls --quiet 2>/dev/null); do
      case "$ref" in ${imagePrefix}/*) ;; *) continue ;; esac
      ${body}
    done
  '';

  kernelLink = "${appSupport}/kernels/default.kernel-arm64";

  # The installed kernel is named after the last component of the
  # recommendation's binaryPath, which carries the kernel version, so a
  # different name means a different recommended kernel.
  kernelScript =
    if cfg.kernel != null then
      ''
        ${runAs} mkdir -p "${appSupport}/kernels"
        ${runAs} ln -sfn "${pkgs.callPackage ./kernel.nix cfg.kernel}" "${kernelLink}"
      ''
    else
      ''
        recommended_kernel=$(${runAs} ${bin} system property list --format json \
          | ${jq} -r '.kernel.binaryPath // empty' || true)
        current_kernel=$(readlink "${kernelLink}" 2>/dev/null || true)
        if [ -z "$recommended_kernel" ]; then
          printf >&2 '\e[1;33mwarning: could not read the recommended container kernel\e[0m\n'
        elif [ "$(basename -- "$current_kernel")" != "$(basename -- "$recommended_kernel")" ]; then
          echo "installing the recommended container kernel..."
          if ! ${runAs} ${bin} system kernel set --recommended --force; then
            if [ -e "${kernelLink}" ]; then
              printf >&2 '\e[1;33mwarning: could not install the recommended container kernel, keeping the current one\e[0m\n'
            else
              printf >&2 '\e[1;33mwarning: could not install a container kernel; containers cannot start until\e[0m\n'
              printf >&2 '\e[1;33m  container system kernel set --recommended\e[0m\n'
              printf >&2 '\e[1;33msucceeds, or the next activation installs it\e[0m\n'
            fi
          fi
        fi
      '';

  autoStartContainers = lib.filterAttrs (_: c: c.autoStart) cfg.containers;
  createdContainers = lib.filterAttrs (_: c: !c.autoStart) cfg.containers;

  # Containers without autoStart are created stopped. The hash of their
  # `create` arguments, as a label, tells whether an existing one still
  # matches the configuration; a changed one is replaced.
  createContainersScript = lib.optionalString (createdContainers != { }) ''
    containers_json=$(${runAs} ${bin} ls --all --format json 2>/dev/null || echo '[]')
    ${lib.concatStrings (
      lib.mapAttrsToList (
        name: c:
        let
          hash = builtins.hashString "sha256" (builtins.toJSON (mkContainerArgs "create" name c { }));
          args = mkContainerArgs "create" name c { "nix-darwin.config" = hash; };
          select = ".[].configuration | select(.id == \"${name}\")";
        in
        ''
          if [ "$(${jq} -r '${select} | .labels["nix-darwin.config"] // ""' <<<"$containers_json")" != ${hash} ]; then
            if [ -n "$(${jq} -r '${select} | .id' <<<"$containers_json")" ]; then
              echo "replacing container ${name}..."
              ${runAs} ${bin} rm --force ${lib.escapeShellArg name} >/dev/null 2>&1 || true
            else
              echo "creating container ${name}..."
            fi
            if ! ${runAs} ${lib.escapeShellArgs args} >/dev/null; then
              printf >&2 '\e[1;33mwarning: could not create container ${name}; the next activation tries again\e[0m\n'
            fi
          fi
        ''
      ) createdContainers
    )}
  '';

  # Names of the containers this module created, by their managed-by label.
  managedContainers = ''
    $(${runAs} ${bin} ls --all --format json 2>/dev/null \
        | ${jq} -r '.[].configuration | select(.labels["managed-by"] == "nix-darwin") | .id' \
        2>/dev/null || true)'';

  # Bind-mount sources (host:container entries with an absolute host path)
  # must exist before `container run`.
  mkMountDirsScript = lib.concatStrings (
    lib.mapAttrsToList (
      name: c:
      lib.optionalString (c.volumes != [ ]) (
        lib.concatMapStrings (
          v:
          let
            hostPath = builtins.head (lib.splitString ":" v);
          in
          lib.optionalString (lib.hasInfix ":" v && lib.hasPrefix "/" hostPath) ''
            if [ ! -d ${lib.escapeShellArg hostPath} ]; then
              echo "creating mount ${hostPath} for container ${name}..."
              ${runAs} mkdir -p ${lib.escapeShellArg hostPath}
            fi
          ''
        ) c.volumes
      )
    ) cfg.containers
  );

  # dockerTools.streamLayeredImage outputs stream a docker-archive; skopeo
  # converts it to the OCI layout `container image load` accepts. The alias is
  # moved before postActivation removes the old version's name, so removing
  # that last name frees the old version's data.
  imageLoadScript = lib.optionalString (cfg.images != { }) ''
    install -d -m 755 -o root -g wheel "${imageStageDir}"
    rm -rf "${imageStageDir}"/*
    ${lib.concatMapStrings (r: ''
      if ${runAs} ${bin} image inspect ${lib.escapeShellArg r.ref} >/dev/null 2>&1; then
        echo "container image ${r.userRef} is current"
      else
        echo "loading container image ${r.userRef}..."
        # Not TMPDIR: `mktemp -d` resolves its base directory from $TMPDIR.
        stage_dir=$(mktemp -d "${imageStageDir}/oci.XXXXXXXX")
        docker_tar="$stage_dir.docker.tar"
        if [ -x "${r.image}" ]; then
          "${r.image}" > "$docker_tar"
        else
          cp "${r.image}" "$docker_tar"
        fi
        ${skopeo} --insecure-policy copy "docker-archive:$docker_tar" "oci:$stage_dir:"${lib.escapeShellArg r.ref}
        rm -f "$docker_tar"
        stage_tar="$stage_dir.tar"
        tar cf "$stage_tar" -C "$stage_dir" .
        chown ${userArg} "$stage_tar"
        chmod 600 "$stage_tar"
        ${runAs} ${bin} image load -i "$stage_tar"
        rm -rf "$stage_dir" "$stage_tar"
      fi
      ${runAs} ${bin} image tag ${lib.escapeShellArg r.ref} ${lib.escapeShellArg r.alias} >/dev/null
    '') (lib.attrValues resolvedImages)}
  '';

  # `container run` and `container create` take the same options.
  mkContainerArgs =
    subcommand: name: c: extraLabels:
    let
      allLabels =
        c.labels
        // extraLabels
        // {
          "managed-by" = "nix-darwin";
        };
    in
    [
      bin
      subcommand
      "--name"
      name
    ]
    ++ lib.optionals (c.entrypoint != null) [
      "--entrypoint"
      c.entrypoint
    ]
    ++ lib.optionals (c.user != null) [
      "--user"
      c.user
    ]
    ++ lib.optionals (c.workdir != null) [
      "--workdir"
      c.workdir
    ]
    ++ (lib.concatMap (e: [
      "--env"
      e
    ]) (lib.mapAttrsToList (k: v: "${k}=${v}") c.env))
    ++ (lib.concatMap (l: [
      "--label"
      l
    ]) (lib.mapAttrsToList (k: v: "${k}=${v}") allLabels))
    ++ (lib.concatMap (v: [
      "--volume"
      v
    ]) c.volumes)
    ++ c.extraArgs
    ++ [ (imageRefs.${c.image} or c.image) ]
    ++ c.cmd;

  # A config change, including a new version of an image from `images`,
  # rewrites this script, so the plist changes and nix-darwin reloads the job;
  # the wrapper then replaces the container.
  mkContainerRunScript =
    name: c:
    pkgs.writeShellScript "container-run-${name}" ''
      # launchd starts this job once the apiserver is registered, which is
      # before it answers.
      for _ in $(seq 30); do
        ${bin} system status >/dev/null 2>&1 && break
        sleep 1
      done
      ${bin} stop ${lib.escapeShellArg name} 2>/dev/null || true
      ${bin} rm ${lib.escapeShellArg name} 2>/dev/null || true
      exec ${lib.escapeShellArgs (mkContainerArgs "run" name c { })}
    '';

  teardownScript = pkgs.writeShellScript "container-teardown" ''
    if [ -d "${appSupport}" ]; then
      echo "tearing down the container runtime..."

      if ${runAs} ${bin} system status >/dev/null 2>&1; then
        for cid in ${managedContainers}; do
          ${runAs} ${bin} stop "$cid" 2>/dev/null || true
          ${runAs} ${bin} rm "$cid" 2>/dev/null || true
        done
        ${forEachManagedImage ''
          ${runAs} ${bin} image rm "$ref" >/dev/null 2>&1 || true
        ''}
      fi

      ${runAs} ${bin} system stop 2>/dev/null || true

      # A pinned kernel is linked from the store; one `container` installed
      # itself stays, like the images.
      if [ -L "${kernelLink}" ] && [[ "$(readlink "${kernelLink}")" == /nix/store/* ]]; then
        ${runAs} rm -f "${kernelLink}"
      fi
    fi

    rm -rf "${imageStageDir}"
  '';

  mkContainerAgent = name: c: {
    command = mkContainerRunScript name c;
    serviceConfig = {
      RunAtLoad = false;
      KeepAlive.OtherJobEnabled."com.apple.container.apiserver" = true;
      StandardOutPath = "${logDir}/container-${name}.log";
      StandardErrorPath = "${logDir}/container-${name}.err";
    };
    managedBy = "services.container.containers.${name}.autoStart";
  };
in
{
  imports = [
    ./options.nix
    ./builders.nix
  ];

  config = lib.mkMerge [
    # Teardown runs from the generation being replaced: an enabled generation
    # carries its own teardown script, and activating a generation without
    # that script runs the old one, from the old generation's store paths.
    # Generations that never enabled the module only run this check.
    {
      system.activationScripts.extraActivation.text = lib.mkBefore ''
        # Read before the launchd step, which can repoint /run/current-system.
        containerOldSystem=$(readlink -f /run/current-system 2>/dev/null || true)
      '';
      system.activationScripts.postActivation.text = lib.mkAfter ''
        for teardown in container-builder-teardown container-teardown; do
          if [ -x "$containerOldSystem/$teardown" ] && [ ! -e "$systemConfig/$teardown" ]; then
            "$containerOldSystem/$teardown"
          fi
        done
      '';
    }

    (lib.mkIf cfg.enable {
      assertions =
        let
          badVolumes = lib.filterAttrs (
            _: c: builtins.any (v: !(lib.hasInfix ":" v)) c.volumes
          ) cfg.containers;
          containerNamePattern = "[A-Za-z0-9][A-Za-z0-9_.-]*";
          badNames = lib.filter (n: builtins.match containerNamePattern n == null) (
            lib.attrNames cfg.containers
          );
          badImages = lib.attrNames (
            lib.filterAttrs (_: img: !(img ? imageName && img ? imageTag)) cfg.images
          );
        in
        [
          {
            assertion = badVolumes == { };
            message = "`services.container.containers.<name>.volumes` entries must contain a ':' (host:container or name:container); offending containers: ${lib.concatStringsSep ", " (lib.attrNames badVolumes)}.";
          }
          {
            assertion = badNames == [ ];
            message = "`services.container.containers` names must match ${containerNamePattern}, as they become launchd labels; offending names: ${lib.concatStringsSep ", " badNames}.";
          }
          {
            assertion = badImages == [ ];
            message = "`services.container.images` values must be `dockerTools` images carrying `imageName` and `imageTag`; offending images: ${lib.concatStringsSep ", " badImages}.";
          }
        ];

      system.checks.text = lib.mkIf config.system.checks.verifyMacOSVersion ''
        IFS=. read -r containerMacOSMajor _ <<<"$(sw_vers -productVersion)"
        if (( containerMacOSMajor < 26 )); then
          printf >&2 '\e[1;31merror: services.container requires macOS 26 or later, aborting activation\e[0m\n'
          printf >&2 '\n'
          printf >&2 'You can override this check by setting:\n'
          printf >&2 '\n'
          printf >&2 '    system.checks.verifyMacOSVersion = false;\n'
          exit 2
        fi
      '';

      environment.systemPackages = [ cfg.package ];

      system.systemBuilderCommands = ''
        ln -s ${teardownScript} $out/container-teardown
      '';

      # One-shot at login: registers the apiserver in this session's launchd
      # domain, which is what the container jobs' KeepAlive waits for.
      launchd.user.agents = {
        container-runtime = {
          script = ''
            ${bin} system status >/dev/null 2>&1 && exit 0
            exec ${bin} system start --disable-kernel-install
          '';
          serviceConfig = {
            RunAtLoad = true;
            KeepAlive.SuccessfulExit = false;
            StandardOutPath = "${logDir}/container-runtime.log";
            StandardErrorPath = "${logDir}/container-runtime.err";
          };
          managedBy = "services.container.enable";
        };
      }
      // lib.mapAttrs' (
        name: c: lib.nameValuePair "container-${name}" (mkContainerAgent name c)
      ) autoStartContainers;

      # Runs before nix-darwin loads the user agents, so the runtime and the
      # images are there when launchd starts the containers.
      system.activationScripts.extraActivation.text = lib.mkAfter (
        lib.concatStrings [
          ''
            # If the apiserver is registered but its binary no longer exists (e.g.
            # package upgrade + nix-collect-garbage), launchd can't activate it and
            # every CLI command hangs.  Deregister the stale service so system start
            # can re-register with the current binary.
            CONTAINER_UID=$(id -u -- ${userArg} 2>/dev/null || echo "")
            if [ -n "$CONTAINER_UID" ]; then
              for domain in "gui/$CONTAINER_UID" "user/$CONTAINER_UID"; do
                APISERVER_BIN=$(launchctl asuser "$CONTAINER_UID" sudo --user=${userArg} -- \
                  launchctl print "$domain/com.apple.container.apiserver" 2>/dev/null \
                  | grep "path = " | awk '{print $3}') || true
                if [ -n "$APISERVER_BIN" ] && [ ! -x "$APISERVER_BIN" ]; then
                  echo "deregistering stale container apiserver from $domain ($APISERVER_BIN)..."
                  launchctl asuser "$CONTAINER_UID" sudo --user=${userArg} -- \
                    launchctl bootout "$domain/com.apple.container.apiserver" 2>/dev/null || true
                fi
              done
            fi

            if ! ${runAs} ${bin} system status >/dev/null 2>&1; then
              echo "starting the container runtime..."
              ${runAs} ${bin} system start --disable-kernel-install
            fi
            ${kernelScript}
          ''
          imageLoadScript
          mkMountDirsScript
        ]
      );

      # nix-darwin has already unloaded the launchd jobs of containers that
      # left the config; this removes the containers themselves. Only containers
      # this module created are touched; anything started by hand is left alone.
      system.activationScripts.postActivation.text = lib.mkAfter ''
        # After the launchd step, so an agent of a container that no longer
        # has autoStart cannot replace the created one.
        ${createContainersScript}

        echo "reconciling containers..."
        DECLARED="${lib.concatStringsSep " " (lib.attrNames cfg.containers)}"
        for cid in ${managedContainers}; do
          KEEP=false
          for d in $DECLARED; do
            if [ "$cid" = "$d" ]; then KEEP=true; break; fi
          done
          if [ "$KEEP" = "false" ]; then
            echo "removing undeclared container $cid..."
            ${runAs} ${bin} stop "$cid" 2>/dev/null || true
            ${runAs} ${bin} rm "$cid" 2>/dev/null || true
          fi
        done

        # Runs after the containers are replaced, and after the load step
        # moved each alias to its new version.
        declared_images=${lib.escapeShellArg (lib.concatLines declaredImageRefs)}
        ${forEachManagedImage ''
          if ! grep -qxF -- "$ref" <<<"$declared_images"; then
            echo "removing container image $ref..."
            ${runAs} ${bin} image rm "$ref" >/dev/null 2>&1 || true
          fi
        ''}
      '';
    })
  ];
}
