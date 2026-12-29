#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Fill the pull-through cache (kit/registry/run.sh) with the images this checkout pins: builder, runner and lava, each with its
# signature and attestation (the tags sha256-<hex>.sig and .att that cosign reads). zot fetches an image from ghcr.io on the
# first request, so a request IS the fill; after it, a job pulls from the cache. PREPARED, NOT ACTIVE: the cron line in
# kit/server.cron is commented out.
#
#   kit/registry/warm.sh      env: REGISTRY_URL (default http://127.0.0.1:5000)
#
# Flow: 1. read the three pinned digests  2. for each image: request the manifest, then the .sig and .att tags
#       3. one line per request; exit 1 if any failed (the first request of an image takes a while: it downloads it)
set -euo pipefail
cd "$(dirname "$0")/../.." || exit 1
. policy/project.env   # PROJECT_REPO
url="${REGISTRY_URL:-http://127.0.0.1:5000}"; rc=0
accept='Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json'

# ask <image> <reference>: one manifest request; counts a failure, never stops (the next image may still work).
ask() {
  if curl -fsS -m 1800 -o /dev/null -H "$accept" "$url/v2/$PROJECT_REPO/$1/manifests/$2"; then echo "OK   $1 $2"
  else echo "FAIL $1 $2" >&2; rc=1; fi
}

for pair in builder:ci/builder.digest runner:kit/runner.digest lava:kit/lava/image.digest; do
  name="${pair%%:*}"; digest="$(tr -d '[:space:]' < "${pair#*:}")"
  ask "$name" "$digest"
  ask "$name" "sha256-${digest#sha256:}.sig"
  ask "$name" "sha256-${digest#sha256:}.att"
done
exit "$rc"
