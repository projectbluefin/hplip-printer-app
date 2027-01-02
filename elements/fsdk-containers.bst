kind: junction

sources:
  - kind: git_repo
    url: github:projectbluefin/fsdk-containers.git
    track: main
    ref: 64c8724ed756ea4cea0011be1d67509d7d3c02ec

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
