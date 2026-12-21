# A kernel from a kata-containers release archive, pinned the way `container`
# describes its recommended kernel (`container system property list`): the
# archive's URL and sha256 digest, and the kernel's path inside it.
{
  lib,
  fetchurl,
  runCommand,
  gnutar,
  xz,
  zstd,
  url,
  digest,
  binaryPath,
}:

let
  archive = fetchurl {
    inherit url;
    sha256 = lib.removePrefix "sha256:" digest;
  };
in
runCommand "container-kernel-${baseNameOf binaryPath}"
  {
    nativeBuildInputs = [
      gnutar
      xz
      zstd
    ];
  }
  ''
    # The kernel may be a symlink to another file in its directory, as
    # kata's vmlinux.container is.
    tar -xf ${archive} --wildcards '*${dirOf binaryPath}/*'
    cp -L ./${binaryPath} $out
  ''
