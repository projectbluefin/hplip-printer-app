kind: junction

sources:
  - kind: git_repo
    url: github:projectbluefin/fsdk-containers.git
    track: main
    ref: 1b539816fa146b420a12c9497953b0b6a71e518b

  # The producer generates this gitignored include from its FSDK junction
  # before invoking bst; `just bst` and `just sbom` regenerate the same
  # gitignored file here via scripts/stage-fsdk-version.sh so the shared
  # runtime layer's key (oci/printing-runtime-layer.bst) stays in sync.
  - kind: local
    path: junction-files/fsdk-containers/include
    directory: include

config:
  options:
    arch: '%{arch}'
