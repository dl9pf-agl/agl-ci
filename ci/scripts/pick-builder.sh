#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Choose where this job pulls the builder image from, and print the reference to use: the image cache of the download server
# (kit/registry, chapter 15, M8) when the host has one and it serves the image, else ghcr.io as before.
#
#   ci/scripts/pick-builder.sh <ghcr.io/<owner>/agl-ci/builder@sha256:...>
#   env: AGL_IMAGE_CACHE   <address>:<port> of the cache; set by kit/run-loop.sh from IMAGE_CACHE in runner.env of the host (the
#                          same value that gives the Docker sidecar --insecure-registry). Empty or unset: ghcr.io, no questions.
#        PICK_TIMEOUT      seconds the pull from the cache may take (default 900)
#
# Why it is safe: only a reference with a DIGEST goes to the cache, and Docker checks the digest of what it receives, so the cache
# cannot change the image; the signature was checked on the digest in the matrix job (verify-release.sh). Why it cannot break a
# job: any trouble (cache down, firewall, address malformed, timeout) falls back to the original reference. The decision goes to
# stderr, the reference alone to stdout, so that a workflow can write it to $GITHUB_ENV.
#
# Flow: 1. no cache, or no digest in the reference: print the original  2. pull the image from the cache with the same path and
# digest  3. on success print the cache reference, else the original
set -euo pipefail
ref="${1:?usage: pick-builder.sh <image reference with a digest>}"
cache="${AGL_IMAGE_CACHE:-}"

# 1. Nothing to choose.
if [ -z "$cache" ]; then echo "$ref"; exit 0; fi
if ! [[ "$cache" =~ ^[A-Za-z0-9.-]+:[0-9]+$ ]]; then
  echo "pick-builder: AGL_IMAGE_CACHE is not <address>:<port>, using $ref" >&2; echo "$ref"; exit 0
fi
case "$ref" in
  ghcr.io/*@sha256:*) ;;
  *) echo "pick-builder: no ghcr.io reference with a digest, using $ref" >&2; echo "$ref"; exit 0 ;;
esac

# 2. and 3. The same path and digest below the cache.
cached="$cache/${ref#ghcr.io/}"
if timeout "${PICK_TIMEOUT:-900}" docker pull -q "$cached" >/dev/null 2>&1; then
  echo "pick-builder: pulled from the cache $cache" >&2; echo "$cached"
else
  echo "pick-builder: the cache did not serve it, using ghcr.io" >&2; echo "$ref"
fi
