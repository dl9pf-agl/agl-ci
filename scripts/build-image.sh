#!/usr/bin/env bash
# Build one image into an OCI archive; print its digest.
# Usage: build-image.sh builder|runner|lava OUT.tar [BUILDER_OCI_TAR]   (run from repo root)
# Same script runs in CI and locally. Two builds at the same time give the same digest; a digest can be reproduced later only
# when Debian is pinned (BASE_DIGEST and SNAPSHOT in docker/pins.env).
# builder: the Yocto build tools.  runner: the builder plus the GitHub runner.  lava: the small LAVA test agent (chapter 21).
#
# Flow, in the order it runs:
#   1. read the pins; SOURCE_DATE_EPOCH = time of the last commit, so file times do not depend on when the build runs
#   2. make sure the pinned BuildKit builder exists
#   3. collect the build arguments: the common ones, then what only one image needs
#   4. build into an OCI archive (no provenance attestations here, they are added when signing) and print its digest
set -euo pipefail
# 1. arguments and pins
img="${1:?builder|runner|lava}"; out="${2:?out.tar}"; btar="${3:-}"
. docker/pins.env
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct)}"
# 2. one builder, created on first use, from the BuildKit image of pins.env
bx=agl-repro
docker buildx inspect "$bx" >/dev/null 2>&1 || docker buildx create --name "$bx" --driver docker-container --driver-opt "image=$BUILDKIT_IMAGE" >/dev/null
# 3. arguments that every image takes
args=(--builder "$bx" -f "docker/$img/Dockerfile" --provenance=false --sbom=false
      --build-arg "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH" --build-arg "BASE_DIGEST=${BASE_DIGEST:-}" --build-arg "SNAPSHOT=${SNAPSHOT:-}")
# runner: built FROM the builder just built (handed in as an archive, not pulled), plus the pinned runner and lint tools
if [ "$img" = runner ]; then
  [ -n "$btar" ] || { echo "runner needs the builder OCI tar" >&2; exit 2; }
  d="$(mktemp -d)"; tar -xf "$btar" -C "$d"
  args+=(--build-context "builder=oci-layout://$d@$(jq -r '.manifests[0].digest' "$d/index.json")"
         --build-arg "RUNNER_VERSION=$RUNNER_VERSION" --build-arg "RUNNER_SHA256=$RUNNER_SHA256"
         --build-arg "ACTIONLINT_VERSION=$ACTIONLINT_VERSION" --build-arg "ACTIONLINT_SHA256=$ACTIONLINT_SHA256"
         --build-arg "ZIZMOR_VERSION=$ZIZMOR_VERSION" --build-arg "ZIZMOR_SHA256=$ZIZMOR_SHA256"
         --build-arg "SHELLCHECK_VERSION=$SHELLCHECK_VERSION" --build-arg "SHELLCHECK_SHA256=$SHELLCHECK_SHA256"
         --build-arg "DOCKER_CLI_VERSION=$DOCKER_CLI_VERSION" --build-arg "DOCKER_CLI_SHA256=$DOCKER_CLI_SHA256")
fi
# lava: the releng-scripts commit that the image carries
[ "$img" != lava ] || args+=(--build-arg "RELENG_REPO=$RELENG_REPO" --build-arg "RELENG_COMMIT=$RELENG_COMMIT")
# Debian not pinned: ask the registry for the current base image and reuse no cached layer, or a second local build would keep
# yesterday's packages. NO_CACHE=1: a cold build also with pins, for checking reproducibility locally.
[ -n "${SNAPSHOT:-}" ] || args+=(--pull --no-cache)
[ -z "${NO_CACHE:-}" ] || args+=(--no-cache)
# 4. rewrite-timestamp clamps file times to SOURCE_DATE_EPOCH; the last line of the output is the digest
docker buildx build "${args[@]}" --output "type=oci,dest=$out,rewrite-timestamp=true" .
d2="$(mktemp -d)"; tar -xf "$out" -C "$d2"; jq -r '.manifests[0].digest' "$d2/index.json"
