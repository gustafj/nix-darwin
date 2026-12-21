# Linux builder image. Generated files use the darwin `pkgs`; only store paths
# come from `linuxPkgs`, or evaluation needs the builder this image provides.
{
  lib,
  pkgs,
  # aarch64-linux package set. x86_64-linux builds run through Rosetta, so
  # nothing in the image itself is x86_64.
  linuxPkgs,
  name,
  # Directory the host bind-mounts; must contain ssh_host_ed25519_key and
  # authorized_keys.
  configMount ? "/etc/nix-builder",
  # Extra lines appended to the guest's /etc/nix/nix.conf.
  extraNixConf ? "",
  tag ? "latest",
}:

let
  entrypointPath = "/bin/nix-builder-entrypoint";

  # The sandbox needs the container to run with CAP_SYS_ADMIN and an unmasked
  # /proc; see the builder's container arguments.
  nixConf = ''
    experimental-features = nix-command flakes
    max-jobs = auto
    cores = 0
    sandbox = true
    trusted-users = root
    build-users-group = nixbld
  ''
  + extraNixConf;

  inherit (linuxPkgs)
    bashInteractive
    cacert
    coreutils
    nix
    openssh
    ;

  binPath = lib.makeBinPath [
    nix
    bashInteractive
    coreutils
    openssh
    linuxPkgs.findutils
    linuxPkgs.gawk
    linuxPkgs.gnugrep
    linuxPkgs.gnused
    linuxPkgs.gnutar
    linuxPkgs.gzip
    linuxPkgs.xz
    linuxPkgs.curl
    linuxPkgs.git
  ];

  caBundle = "${cacert}/etc/ssl/certs/ca-bundle.crt";

  # SetEnv rather than rc files so `nix daemon --stdio` over ssh-ng finds nix.
  sshdConfig = ''
    Port 22
    AddressFamily any
    ListenAddress 0.0.0.0

    HostKey /etc/ssh/ssh_host_ed25519_key

    PermitRootLogin prohibit-password
    PubkeyAuthentication yes
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    AuthorizedKeysFile /root/.ssh/authorized_keys
    UsePAM no
    StrictModes yes

    PrintMotd no
    X11Forwarding no
    AllowTcpForwarding no
    PidFile /run/sshd.pid

    SetEnv PATH=${binPath}
    SetEnv NIX_SSL_CERT_FILE=${caBundle}
    SetEnv SSL_CERT_FILE=${caBundle}

    Subsystem sftp ${openssh}/libexec/sftp-server
  '';

  # Enough build users for max-jobs on any core count the builder is given.
  buildUsers = lib.genList (i: {
    name = "nixbld${toString (i + 1)}";
    uid = 30001 + i;
  }) 32;
  buildUserNames = lib.concatMapStringsSep "," (u: u.name) buildUsers;
  buildUserLines = f: lib.concatMapStringsSep "\n" f buildUsers;
  buildUserPasswd = buildUserLines (
    u: "${u.name}:x:${toString u.uid}:30000:Nix build user:/var/empty:${coreutils}/bin/false"
  );
  buildUserShadow = buildUserLines (u: "${u.name}:!:1::::::");

  rootfs = pkgs.runCommand "nix-builder-rootfs" { } ''
    mkdir -p $out/etc/nix $out/etc/ssh $out/etc/ssl/certs $out/root $out/bin
    mkdir -p $out/var/empty $out/run
    mkdir -p $out${configMount}

    cp ${pkgs.writeText "sshd_config" sshdConfig} $out/etc/ssh/sshd_config
    cp ${pkgs.writeText "nix.conf" nixConf} $out/etc/nix/nix.conf

    cat > $out/etc/passwd <<'EOF'
    root:x:0:0:System administrator:/root:${bashInteractive}/bin/bash
    sshd:x:74:74:sshd privilege separation:/var/empty:${coreutils}/bin/false
    nobody:x:65534:65534:Nobody:/var/empty:${coreutils}/bin/false
    ${buildUserPasswd}
    EOF

    cat > $out/etc/group <<'EOF'
    root:x:0:
    sshd:x:74:
    nogroup:x:65534:
    nixbld:x:30000:${buildUserNames}
    EOF

    # Key-only: no password hash exists for any account.
    cat > $out/etc/shadow <<'EOF'
    root:*:1::::::
    sshd:!:1::::::
    nobody:!:1::::::
    ${buildUserShadow}
    EOF

    cat > $out/etc/nsswitch.conf <<'EOF'
    passwd:    files
    group:     files
    shadow:    files
    hosts:     files dns
    services:  files
    EOF

    ln -s ${bashInteractive}/bin/bash $out/bin/sh
    ln -s ${caBundle} $out/etc/ssl/certs/ca-certificates.crt
  '';

  entrypoint = pkgs.writeTextFile {
    name = "nix-builder-entrypoint";
    executable = true;
    destination = entrypointPath;
    text = ''
      #!${bashInteractive}/bin/bash
      set -euo pipefail

      export PATH=${binPath}
      export NIX_SSL_CERT_FILE=${caBundle}
      export SSL_CERT_FILE=${caBundle}

      log() { printf '[nix-builder] %s\n' "$*" >&2; }

      for required in ssh_host_ed25519_key authorized_keys; do
        if [ ! -f "${configMount}/$required" ]; then
          log "FATAL: ${configMount}/$required is missing; is the config directory mounted?"
          exit 1
        fi
      done

      install -d -m 755 /run /etc/ssh /var/empty
      install -d -m 700 /root/.ssh
      install -d -m 1777 /tmp

      install -m 600 ${configMount}/ssh_host_ed25519_key /etc/ssh/ssh_host_ed25519_key
      install -m 600 ${configMount}/authorized_keys /root/.ssh/authorized_keys

      log "starting nix-daemon"
      ${nix}/bin/nix-daemon &

      log "starting sshd on port 22"
      exec ${openssh}/bin/sshd -D -e -f /etc/ssh/sshd_config
    '';
  };
in
pkgs.dockerTools.streamLayeredImage {
  inherit name tag;
  architecture = "arm64";

  contents = [
    rootfs
    entrypoint
  ];

  # The guest runs `nix daemon --stdio`, so it needs a populated
  # /nix/var/nix/db for the store paths shipped in the image.
  includeNixDB = true;

  config = {
    Entrypoint = [ entrypointPath ];
    Env = [
      "PATH=${binPath}"
      "NIX_SSL_CERT_FILE=${caBundle}"
      "SSL_CERT_FILE=${caBundle}"
      "HOME=/root"
      "USER=root"
      "NIX_PAGER=cat"
    ];
    ExposedPorts = {
      "22/tcp" = { };
    };
  };
}
