kind: junction

sources:
  - kind: git_repo
    url: github:projectbluefin/fsdk-containers.git
    track: main
    ref: f1829a0098983496bffefa11e04d7ac603592561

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
