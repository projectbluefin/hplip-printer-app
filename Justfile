# BuildStream runs in the pinned freedesktop-sdk builder image. The tag names
# the source commit for readability, but a registry tag is mutable — the
# @sha256 digest is the immutable pin podman actually pulls by. When bumping
# the tag, refresh the digest too:
#   skopeo inspect --format '{{.Digest}}' docker://<image>:<tag>
bst2_image := env("BST2_IMAGE", "registry.gitlab.com/freedesktop-sdk/infrastructure/freedesktop-sdk-docker-images/bst2:64eb0b4930d57a92710822898fb73af6cc1ae35d@sha256:2ca3b449b594e9284bd60f436a4efad1365116b7d3d7129fd08b7a4f459d3561")
image_ref := "ghcr.io/projectbluefin/hplip-printer-app:build"

default:
    @just --list

bst *ARGS:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p "${HOME}/.cache/buildstream"
    "{{ justfile_directory() }}/scripts/stage-fsdk-version.sh"
    podman run --rm \
        --privileged \
        --device /dev/fuse \
        --network=host \
        -v "{{ justfile_directory() }}:/src:rw" \
        -v "${HOME}/.cache/buildstream:/root/.cache/buildstream:rw" \
        -w /src \
        "{{ bst2_image }}" \
        bash -c 'bst "$@"' -- --no-interactive ${BST_FLAGS:-} {{ ARGS }}

validate:
    tests/source-pins.sh
    tests/fsdk-pin.sh
    tests/stage-fsdk-version.sh
    # Also run by path-filtered workflows, which skip the merge queue and publish.
    sh tests/hp-discovery.sh
    sh tests/hp-plugin-state.sh
    tests/run-plugin-arch-tests.sh
    tests/run-download-policy-tests.sh
    just bst show --deps all oci/hplip-printer-app.bst
    just check-entrypoint

# Entrypoint checks that need no image build.
# Needs PyYAML for the workflow tests: pip install -r .github/requirements-ci.txt
check-entrypoint:
    #!/usr/bin/env bash
    set -euo pipefail
    shopt -s nullglob
    tests=(tests/entrypoint-*.sh)
    if [ ${#tests[@]} -eq 0 ]; then
        echo "no tests/entrypoint-*.sh found" >&2
        exit 1
    fi
    for t in "${tests[@]}"; do
        echo "==> $t"
        bash "$t"
    done
    python3 -m unittest discover -s tests -p 'test_renovate.py'
    python3 tests/test_python_install_pins.py
    python3 tests/test_cosign_version.py
    python3 tests/test_publish_attestation.py
    python3 tests/test_publish_readback_retry.py
    python3 tests/test_publish_stable_guard.py
    python3 tests/test_hpcups_black_raster.py
    python3 tests/test_entrypoint_common.py
    python3 tests/test_makefile_testpage.py
    python3 tests/test_bst_cache_prune.py
    python3 tests/test_hpcups_colour_buffers.py
    python3 tests/test-plugin-page.py
    python3 tests/test_validate_wiring.py
    bash tests/runtime-parent.sh
    bash tests/prepare-parent.sh
    bash tests/sbom-retry.sh

fetch:
    just bst source fetch --ignore-project-source-remotes --source-remote https://cache.projectbluefin.io:11001 --deps all oci/hplip-printer-app.bst

# Resolve the shared printing runtime layer for the pinned junction, verify
# its signature and stage that same digest as the OCI parent. Needs cosign,
# skopeo and jq on the host.
#
# The layer is looked up, verified and copied over the network, so a failure is
# retried twice. PARENT_RETRY_DELAY sets the seconds between attempts.
prepare-parent:
    #!/usr/bin/env bash
    set -euo pipefail
    for attempt in 1 2 3; do
        if bash scripts/fetch-runtime-parent.sh; then
            exit 0
        fi
        echo "prepare-parent failed (attempt ${attempt}/3)" >&2
        if [[ "$attempt" -lt 3 ]]; then sleep "${PARENT_RETRY_DELAY:-15}"; fi
    done
    exit 1

build:
    just prepare-parent
    just bst build oci/hplip-printer-app.bst
    just export

export:
    #!/usr/bin/env bash
    set -euo pipefail
    rm -rf .build-out
    just bst artifact checkout oci/hplip-printer-app.bst --directory /src/.build-out
    image_id="$(podman pull -q oci:.build-out)"
    # Keep .build-out: releases publish this layout directly, since container
    # storage may recompress layer 0 and break the shared digest.
    podman tag "$image_id" "{{ image_ref }}"

verify:
    just validate
    just build
    just check-shared-layer
    tests/oci-appliance.sh
    tests/coexistence.sh
    just check-no-devel
    just check-slim-paths
    just check-no-remote-login-records

# Layer 0 of the built image must be the shared runtime layer, byte for byte,
# so families pinned to the same fsdk-containers ref share one download.
check-shared-layer layout=".build-out":
    #!/usr/bin/env bash
    set -euo pipefail
    parent="$(skopeo inspect --raw oci:runtime-parent:layer | jq -r '.layers[0].digest')"
    child="$(skopeo inspect --raw "oci:{{ layout }}" | jq -r '.layers[0].digest')"
    echo "parent=${parent} child=${child}"
    [[ "${parent}" == sha256:* && "${parent}" == "${child}" ]]

# Avahi's sample ssh/sftp-ssh records must not ship in an appliance that
# serves neither. Image-level, so `just verify` catches a reintroduction
# without host networking.
check-no-remote-login-records:
    #!/usr/bin/env bash
    set -euo pipefail
    podman run --rm --entrypoint /usr/bin/bash "{{ image_ref }}" -ec '
        test ! -e /etc/avahi/services/ssh.service
        test ! -e /etc/avahi/services/sftp-ssh.service
    '
    echo "OK: no SSH/SFTP service records in {{ image_ref }}"

# Requires host Avahi and avahi-browse on a quiet test LAN; not part of
# `just verify`. Observes real records before and after startup/restart.
verify-service-advertisements:
    just build
    tests/service-advertisements.sh

# No devel content in the image (fsdk-containers printing-base consumer rule 5)
check-no-devel:
    #!/usr/bin/env bash
    set -euo pipefail
    IMAGE="{{ image_ref }}"
    root="$(mktemp -d)"
    ctr="$(podman create "${IMAGE}" /none)"
    trap 'podman rm -f "${ctr}" >/dev/null; chmod -R u+w "${root}"; rm -rf "${root}"' EXIT
    podman export "${ctr}" | tar -C "${root}" -xf -
    bad="$(cd "${root}" && find . -path ./usr/share/licenses -prune -o \( -path ./usr/include -o -name '*.a' -o -name '*.la' \
          -o -type d -name pkgconfig -o -type d -name cmake \) -print -quit)"
    [ -z "${bad}" ] || { echo "devel content in ${IMAGE}: ${bad}" >&2; exit 1; }
    echo "OK: no devel content in ${IMAGE}"

# Recheck the pinned shared recipe and this application's removals in the
# exported image, including dangling symlinks and literal paths.
check-slim-paths:
    #!/usr/bin/env bash
    set -euo pipefail
    IMAGE="{{ image_ref }}"
    root="$(mktemp -d)"
    patterns="$(mktemp)"
    ctr=""
    trap 'if [ -n "${ctr}" ]; then podman rm -f "${ctr}" >/dev/null; fi; chmod -R u+w "${root}"; rm -rf "${root}"; rm -f "${patterns}"' EXIT
    just bst show --deps none --format '%{vars}' oci/hplip-printer-app.bst |
        python3 -c 'import sys, yaml; v = yaml.safe_load(sys.stdin); print(v["slim-printing-forbidden-paths"]); print(v["app-forbidden-paths"])' > "${patterns}"
    ctr="$(podman create "${IMAGE}" /none)"
    podman export "${ctr}" | tar -C "${root}" -xf -
    shopt -s nullglob globstar
    bad=0
    while IFS= read -r pattern; do
        [ -n "${pattern}" ] || continue
        for match in "${root}"/${pattern}; do
            [ -e "${match}" ] || [ -L "${match}" ] || continue
            echo "forbidden path in ${IMAGE}: ${match#"${root}"}" >&2
            bad=1
        done
    done < "${patterns}"
    [ "${bad}" -eq 0 ]
    echo "OK: no forbidden slim paths in ${IMAGE}"

# The commit pins only buildstream-sbom itself. --no-build-isolation and
# --no-deps make pip use the packages already in the pinned bst2 image,
# instead of downloading the newest helper packages into the publish job.
sbom:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p "${HOME}/.cache/buildstream" "${HOME}/.cache/pip"
    "{{ justfile_directory() }}/scripts/stage-fsdk-version.sh"
    revision="$(git rev-parse HEAD)"
    podman run --rm \
        --privileged \
        --device /dev/fuse \
        --network=host \
        -v "{{ justfile_directory() }}:/src:rw" \
        -v "${HOME}/.cache/buildstream:/root/.cache/buildstream:rw" \
        -v "${HOME}/.cache/pip:/root/.cache/pip:rw" \
        -w /src \
        -e XDG_CONFIG_HOME \
        -e REVISION="$revision" \
        "{{ bst2_image }}" \
        bash -c '
            for attempt in 1 2 3; do
                pip install --quiet --no-build-isolation --no-deps git+https://gitlab.com/BuildStream/buildstream-sbom.git@0706fec3bedf6f73bd9d2fed32c2aed585feef8d && break
                echo "buildstream-sbom install failed (attempt ${attempt}/3)" >&2
                if [[ "$attempt" -eq 3 ]]; then exit 1; fi
                sleep 5
            done
            # Loading the graph fetches the junctions. The git plugin reports an
            # upstream 503 as permanent, so BuildStream network-retries does not
            # cover it (ghostscript-printer-app issue 223). Junctions already
            # fetched stay in the mounted cache for the next attempt.
            for attempt in 1 2 3; do
                buildstream-sbom oci/hplip-printer-app.bst \
                    --spdx-name hplip-printer-app \
                    --spdx-namespace "https://github.com/projectbluefin/hplip-printer-app/sbom/${REVISION}" \
                    --spdx-creator "Tool: buildstream-sbom" \
                    --spdx-creator "Organization: projectbluefin" \
                    --deps all \
                    --output /src/hplip-printer-app.spdx.json && break
                echo "SBOM generation failed (attempt ${attempt}/3)" >&2
                if [[ "$attempt" -eq 3 ]]; then exit 1; fi
                sleep $((attempt * 30))
            done
        '
