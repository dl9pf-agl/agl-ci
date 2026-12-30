# shellcheck shell=bash
# SPDX-License-Identifier: MIT
# Sourced by setup.sh/build.sh/validate.sh/scripts/aglsetup.sh (and the Makefile's shell/lock
# targets). Four things live here:
#
# 1. parse_common_args() - the --machine/--features/--target/--extra-features/--sdk-allowed
#    CLI parsing shared verbatim by all three scripts (was duplicated 3x before, see WIP.md
#    "round 11").
# 2. matrix_fields() - the "look up one or more ci/build-matrix.yaml fields for the current
#    MACHINE/FEATURES/MATRIX_TARGET/EXTRA_FEATURES" call, shared by all three scripts (each
#    wants a different field set: setup.sh needs kasfiles+eula, build.sh needs
#    kasfiles+target+sdk, validate.sh needs kasfiles+target).
# 3. run_machine_setup_hooks() - the machine-keyed EULA-accept and h3ulcb/m3ulcb proprietary
#    package hook, shared by setup.sh (matrix-backed) and scripts/aglsetup.sh (matrix-free) -
#    both just need the machine name, nothing matrix-entry-specific.
# 4. kas_extra_includes()/kas_ci_includes()/kas_runtime_args() - support two optional,
#    independent local-developer conveniences, never used in CI unless these env vars are
#    explicitly set there too:
#
#   AGL_SSTATE_DIR   - a persistent SSTATE_DIR shared across checkouts/machines/features,
#                       e.g. `export AGL_SSTATE_DIR=$HOME/.yocto/sstate-cache`. Bind-mounted
#                       into the container at the same path and wired into kas via the
#                       kas/local/sstate-shared.yml fragment. Left unset, SSTATE_DIR
#                       falls back to oe-core's own default (build/sstate-cache, inside the
#                       repo work dir) - which is exactly what the GitHub Actions/GitLab CI
#                       cache configs already target, so CI needs no changes.
#   AGL_DL_DIR       - same for DOWNLOADS (kas/local/dl-shared.yml).
#   AGL_MIRROR_URL   - http(s) URL (no trailing slash) of a source and sstate mirror laid out like kit/mirror:
#                       $URL/dl/ and $URL/sstate/<DEFAULTTUNE>/. Wired in through the kas/local/mirrors.yml fragment
#                       (PREMIRRORS and SSTATE_MIRRORS) and forwarded into the container; nothing is mounted.
#   AGL_GIT_MIRROR   - set to 1 (needs AGL_MIRROR_URL): kas clones the layers from $AGL_MIRROR_URL/git/<host>/<path> instead of the
#                       original URL (KAS_PREMIRRORS). Opt-in because kas has no fallback: a mirror that is down or lacks a
#                       repository fails the checkout (kit/mirror/git-mirrors.sh fills it).
#   KAS_CLONE_DEPTH  - number of commits kas clones and fetches (kas's own variable). In CI (CI=true) and without AGL_GIT_MIRROR the
#                       default is 1 (shallow, see kas_clone_depth below); 0 = full clones. Outside CI kas's default applies (full).
#   AGL_HASHSERV_RW  - "host:port" of the shared read-write hash equivalence server (kas/local/hashserv-rw.yml). TRUSTED builds only.
#   AGL_HASHSERV_UPSTREAM - "host:port" of the shared READ-ONLY server (kas/local/hashserv-upstream.yml): the build runs its own
#                       private local server that reads from it. For untrusted builds. The two are mutually exclusive.
#   AGL_VULNSCOUT    - set to 1: enables VulnScout (github.com/savoirfairelinux/meta-vulnscout), a second, independent
#                       CVE/vulnerability scanner. Which kas/local/ fragment gets added depends on CI, not just this
#                       flag: with CI=true (every agl-ci job), kas/local/vulnscout-sbom.yml - plain SBOM generation
#                       only (create-spdx, no docker); the scan itself then runs from the trusted runner side, against
#                       that SBOM, via ci/scripts/vulnscout-scan.sh (the workflow step `scan (vulnscout)`, report-only).
#                       Without CI=true (a developer's own workstation),
#                       kas/local/vulnscout.yml - the full bbclass, including its own `docker` calls from inside the
#                       build: fine on a workstation (the developer already has full access to their own Docker daemon),
#                       never fine in CI (that would hand the untrusted build environment access to the privileged
#                       sidecar Docker daemon only the trusted runner is meant to reach - manual chapter 05).
#   AGL_TROWL        - set to 1: scans every built image with trowl, inside the bitbake build (kas/feature/trowl.yml: meta-trowl
#                       and OE-Core's sbom-cve-check fragment, no docker). The report is written to
#                       ${DEPLOY_DIR_IMAGE}/report-trowl. A failed scan only warns; it never fails the build.
#   AGL_SITE_CONF    - path to a personal site.conf, e.g. `export AGL_SITE_CONF=$HOME/.yocto/site.conf`.
#                       bitbake auto-includes conf/site.conf from the build dir with no kas
#                       config changes needed - this just bind-mounts the file into place
#                       (read-only) at /work/build/conf/site.conf, kas-container's fixed
#                       mount point for the repo/work dir.
#
# Both can be set together; if your site.conf also sets SSTATE_DIR, keep the two in sync
# yourself (this script mounts the directory named by AGL_SSTATE_DIR verbatim, it doesn't
# parse site.conf to discover it).

# Sets MACHINE/FEATURES/MATRIX_TARGET/EXTRA_FEATURES/SDK_ALLOWED as globals from "$@". Example:
#   MACHINE="" FEATURES="" MATRIX_TARGET="" EXTRA_FEATURES="" SDK_ALLOWED=""
#   parse_common_args --machine qemux86-64 --features agl-demo --target agl-ivi-demo-flutter
#   echo "$MACHINE $FEATURES $MATRIX_TARGET"   # -> qemux86-64 agl-demo agl-ivi-demo-flutter
# --sdk-allowed is only read by build.sh; setup.sh/validate.sh just never look at $SDK_ALLOWED.
# --target sets MATRIX_TARGET, not TARGET, because build.sh separately computes the actual
# resolved bitbake target name (via `_compose_kasfiles.py --fields target`) into a variable
# called TARGET - two different things, kept apart on purpose.
# ENGINE = this directory (agl-ci/ci/scripts); TREE = the build tree (agl-ucb checkout + layers), AGL_TREE or cwd.
ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TREE="$(cd "${AGL_TREE:-$PWD}" && pwd)"; export AGL_TREE="$TREE"
# Python with PyYAML: the kas venv of the builder/runner image, else the system python3.
PY=python3; [ ! -x /opt/kas/bin/python ] || PY=/opt/kas/bin/python
# CI-only kas fragments ship with the engine; kas needs them inside the work dir.
mkdir -p "$TREE/build/ci-kas" && cp "$ENGINE/../kas/"*.yml "$TREE/build/ci-kas/"

# kas_run <kas subcommand and args>: KAS_EXEC=kas-container (default) runs in the container image
# (KAS_CONTAINER_IMAGE, engine KAS_CONTAINER_ENGINE, default docker); KAS_EXEC=kas runs kas in the current
# environment (e.g. inside the signed runner image). Tools run by kas see the tree at $KAS_WORKDIR.
if [ "${KAS_EXEC:-kas-container}" = kas ]; then export AGL_WORKDIR="$TREE"; else export AGL_WORKDIR=/work; fi
# --- begin premirrors (ci/scripts/premirror_test.sh runs this block)
# KAS_PREMIRRORS for AGL_GIT_MIRROR: one line per mirrored host and no backslash anywhere. kas-container forwards the variable with
# `eval echo` under /bin/sh (dash on Debian and Ubuntu, whose echo interprets backslash escapes); the first proof build (2026-11-16) got a
# control character in the clone URL where "\1" stood. So no back-reference and no backslash is used.
# First matching line wins. The repo under test (AGL_PIN_URL, for a fork pull request the fork) is not on the mirror and must be
# cloned from where it is: its line maps it to itself, first; so do the repositories of our own organisation (see below). A host that
# is not listed is cloned from its origin.
agl_premirrors() {
  local h out=""
  if [ -n "${AGL_PIN_URL:-}" ]; then
    [[ "$AGL_PIN_URL" =~ ^https?://[A-Za-z0-9._/-]+$ ]] || { echo "kas_run: AGL_PIN_URL has unexpected characters: $AGL_PIN_URL" >&2; return 1; }
    out="^${AGL_PIN_URL//./[.]}\$ ${AGL_PIN_URL}"$'\n'
  fi
  # The layers of our own organisation float on their branch (kas warns "branch without commit"). A mirror is only as new as its last
  # update, so a mirrored tip is old and kas builds old code without an error. These are cloned from where they are: the prefix maps to
  # itself (re.sub replaces only the matched part, so no back-reference is needed). AGL_GIT_DIRECT: URL prefixes, each ending in /;
  # default: the organisation of the workflow (GITHUB_REPOSITORY_OWNER, also set for a fork pull request: it is the base repository's).
  local p
  for p in ${AGL_GIT_DIRECT:-${GITHUB_REPOSITORY_OWNER:+https://github.com/$GITHUB_REPOSITORY_OWNER/}}; do
    [[ "$p" =~ ^https?://[A-Za-z0-9._/-]+/$ ]] || { echo "kas_run: AGL_GIT_DIRECT entry is not a URL prefix ending in /: $p" >&2; return 1; }
    out+="^${p//./[.]} ${p}"$'\n'
  done
  for h in ${AGL_GIT_MIRROR_HOSTS:-github.com git.openembedded.org git.yoctoproject.org code.qt.io}; do
    [[ "$h" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "kas_run: AGL_GIT_MIRROR_HOSTS entry has unexpected characters: $h" >&2; return 1; }
    out+="^https?://${h//./[.]}/ ${AGL_MIRROR_URL}/git/${h}/"$'\n'
  done
  printf '%s' "${out%$'\n'}"
}
# --- end premirrors
# --- begin kas_checkout (ci/scripts/kas-checkout_test.sh runs this block)
# kas has no fallback: a repository the git mirror lacks (new in a kas file, or a pin that was just bumped) fails the checkout.
# kas_checkout <kas files>: check the repositories out; if that fails while the git mirror is on, once more from the original URLs,
# with a warning. Repositories that are present are not touched by the later kas runs, so this is the only place that needs it.
kas_checkout() {
  kas_run checkout "$@" && return 0
  [ -n "${AGL_GIT_MIRROR:-}" ] || return 1
  echo "::warning title=git mirror miss::the checkout through the git mirror failed; cloning from the original URLs instead" >&2
  ( unset AGL_GIT_MIRROR KAS_PREMIRRORS; kas_run checkout "$@" )
}
# --- end kas_checkout
# --- begin clone depth (ci/scripts/clone-depth_test.sh runs this block)
# kas_clone_depth: shallow clones (KAS_CLONE_DEPTH=1) for every kas run of a CI job. A job clones about twenty repositories; with depth 1
# kas fetches only the pinned commit (or the tip of the branch of a floating layer), a few MB instead of hundreds. Tested 2026-12-10: all
# 21 pinned repositories of agl-ucb answer `git fetch --depth 1 origin <commit>` (github.com, git.openembedded.org, git.yoctoproject.org,
# code.qt.io). Off outside CI, so that a developer keeps the history; off with the git mirror, which is plain HTTP and cannot serve a
# shallow request (the fallback of kas_checkout runs without the mirror and gets depth 1 again). The mirror is recognised by
# KAS_PREMIRRORS, not only by AGL_GIT_MIRROR: fetch.sh unsets AGL_GIT_MIRROR but keeps KAS_PREMIRRORS for its kas run, and the
# first nightly with depth 1 (2026-12-29) failed 13 fetch jobs with "dumb http transport does not support shallow capabilities". A value set by the caller wins:
# KAS_CLONE_DEPTH=0 asks for full clones. kas skips its "does the branch contain the commit" check on shallow clones.
kas_clone_depth() {
  [ "${CI:-}" = true ] && [ -z "${AGL_GIT_MIRROR:-}" ] && [ -z "${KAS_PREMIRRORS:-}" ] || return 0
  export KAS_CLONE_DEPTH="${KAS_CLONE_DEPTH:-1}"
}
# --- end clone depth
kas_run() {
  local v
  for v in AGL_HASHSERV_RW AGL_HASHSERV_UPSTREAM; do   # these end up in bitbake configuration: allow only host:port
    [[ -z "${!v:-}" || "${!v}" =~ ^[A-Za-z0-9._-]+:[0-9]+$ ]] || { echo "kas_run: $v must be host:port, got: ${!v}" >&2; return 1; }
  done
  if [ -n "${AGL_HASHSERV_RW:-}" ] && [ -n "${AGL_HASHSERV_UPSTREAM:-}" ]; then
    echo "kas_run: AGL_HASHSERV_RW and AGL_HASHSERV_UPSTREAM are mutually exclusive" >&2; return 1
  fi
  case "${AGL_MIRROR_URL:-}" in ""|http://*|https://*) ;; *) echo "kas_run: AGL_MIRROR_URL must be an http(s) URL: $AGL_MIRROR_URL" >&2; return 1 ;; esac
  [ -z "${AGL_MIRROR_URL:-}" ] || export AGL_MIRROR_URL="${AGL_MIRROR_URL%/}"
  if [ -n "${AGL_GIT_MIRROR:-}" ]; then
    [ -n "${AGL_MIRROR_URL:-}" ] || { echo "kas_run: AGL_GIT_MIRROR needs AGL_MIRROR_URL" >&2; return 1; }
    KAS_PREMIRRORS="$(agl_premirrors)" || return 1; export KAS_PREMIRRORS   # kas-container forwards it into the container
  fi
  kas_clone_depth   # kas-container forwards KAS_CLONE_DEPTH into the container
  if [ "${KAS_EXEC:-kas-container}" = kas ]; then
    (cd "$TREE" && KAS_WORK_DIR="$TREE" kas "$@")
  else
    # shellcheck disable=SC2046
    (cd "$TREE" && KAS_WORK_DIR="$TREE" KAS_CONTAINER_ENGINE="${KAS_CONTAINER_ENGINE:-docker}" kas-container $(kas_runtime_args) "$@")
  fi
}

parse_common_args() {
  MACHINE=""
  FEATURES=""
  MATRIX_TARGET=""      # disambiguates when several images share machine+features
  EXTRA_FEATURES=""     # local-only extras layered on top of a matched entry, e.g. agl-devel
  SDK_ALLOWED="false"
  while [ $# -gt 0 ]; do
    case "$1" in
      --machine) MACHINE="$2"; shift 2 ;;
      --features) FEATURES="$2"; shift 2 ;;
      --target) MATRIX_TARGET="$2"; shift 2 ;;
      --extra-features) EXTRA_FEATURES="$2"; shift 2 ;;
      --sdk-allowed) SDK_ALLOWED="$2"; export SDK_ALLOWED; shift 2 ;;
      *) echo "$(basename "$0"): unknown argument: $1" >&2; exit 2 ;;
    esac
  done
  [ -n "$MACHINE" ] || { echo "$(basename "$0"): --machine is required" >&2; exit 2; }
}

# Looks up "$1" (comma-separated ci/scripts/_compose_kasfiles.py --fields names, e.g.
# "kasfiles,target,sdk") against MACHINE/FEATURES/MATRIX_TARGET/EXTRA_FEATURES, one matrix
# lookup instead of one call per field, and fills the _MATRIX_FIELDS array (index 0 = first
# requested field, etc). Uses a plain variable + here-string (not `mapfile -t arr < <(cmd)`
# directly) so a lookup failure (e.g. no matching matrix entry) still triggers the caller's
# `set -e`, which process substitution's exit status would not.
matrix_fields() {
  local _raw
  _raw="$("$PY" "$ENGINE/_compose_kasfiles.py" --machine "$MACHINE" --features "$FEATURES" --target "$MATRIX_TARGET" --extra-features "$EXTRA_FEATURES" --fields "$1")"
  mapfile -t _MATRIX_FIELDS <<< "$_raw"
}

# Machine-keyed setup hooks shared by setup.sh and scripts/aglsetup.sh: EULA auto-accept
# (CI only) and the h3ulcb/m3ulcb proprietary R-Car package copy. Takes $1=machine. Assumes
# cwd is already the repo root (every caller cd's there before sourcing this file). Looks up
# EULA via `_matrix.py --machine-eula` (a flat machine-keyed table, independent of any
# (machine, features) matrix row) rather than matrix_fields(), so this works identically
# whether the caller is matrix-backed or matrix-free.
run_machine_setup_hooks() {
  local machine="$1" eula
  eula="$("$PY" "$ENGINE/_matrix.py" --machine-eula "$machine")"

  # EULA (decision: CI auto-accepts, local dev keeps the interactive prompt unless it
  # already set the env var itself).
  if [ "$eula" = "True" ] && [ "${CI:-}" = "true" ]; then
    local machine_upper
    machine_upper="$(echo "$machine" | tr 'a-z-' 'A-Z_')"
    export "EULA_${machine_upper}=1"
    echo "$(basename "$0"): CI run, auto-accepting EULA via EULA_${machine_upper}=1"
  fi

  # h3ulcb/m3ulcb proprietary R-Car gfx/multimedia package copy (aglsetup.sh's 50_setup.sh
  # equivalent - imperative, no kas mechanism for this). Applies to h3ulcb, h3ulcb-kf,
  # m3ulcb, m3ulcb-kf only, not the -nogfx variants. CI never has the proprietary zips
  # (no credentials/redistribution rights - see docs/setup.md) and never builds these 4
  # machines (ci/build-matrix.yaml gives them tiers: []); this only matters for local use.
  case "$machine" in
    h3ulcb|h3ulcb-kf|m3ulcb|m3ulcb-kf)
      local hook="meta-agl/meta-agl-bsp/meta-rcar-gen3/scripts/setup_mm_packages.sh"
      if [ -f "$hook" ]; then
        echo "$(basename "$0"): running proprietary R-Car package hook for $machine"
        # setup_mm_packages.sh only defines copy_mm_packages(), the caller must source it
        # and invoke the function (matches meta-agl/templates/machine/h3ulcb/50_setup.sh).
        # Subshell: the function cd's around and we don't want that to affect the caller.
        (
          export METADIR="$PWD"
          # shellcheck source=/dev/null
          source "$hook"
          copy_mm_packages
        ) || echo "$(basename "$0"): WARNING: proprietary package setup failed/incomplete" \
                  "for $machine - see docs/setup.md for what's required on your workstation" >&2
      else
        echo "$(basename "$0"): WARNING: $hook not found, skipping proprietary package setup for $machine" >&2
      fi
      ;;
  esac
}

kas_extra_includes() {
  if [ -n "${AGL_SSTATE_DIR:-}" ]; then
    printf ':kas/local/sstate-shared.yml'
  fi
  kas_dl_include
  if [ -n "${AGL_MIRROR_URL:-}" ]; then
    printf ':kas/local/mirrors.yml'
  fi
  if [ -n "${AGL_HASHSERV_RW:-}" ]; then
    printf ':kas/local/hashserv-rw.yml'
  fi
  if [ -n "${AGL_HASHSERV_UPSTREAM:-}" ]; then
    printf ':kas/local/hashserv-upstream.yml'
  fi
  if [ -n "${AGL_VULNSCOUT:-}" ]; then
    # CI never gets the fragment that lets the build call docker itself - see the doc comment above.
    if [ "${CI:-}" = "true" ]; then
      printf ':kas/local/vulnscout-sbom.yml'
    else
      printf ':kas/local/vulnscout.yml'
    fi
  fi
  if [ -n "${AGL_TROWL:-}" ]; then
    printf ':kas/feature/trowl.yml'
  fi
}

# Only the shared downloads. For configs that must not write into the shared sstate (yocto-check-layer).
kas_dl_include() {
  if [ -n "${AGL_DL_DIR:-}" ]; then
    printf ':kas/local/dl-shared.yml'
  fi
}

# kas/ci-only.yml carries agl-devel (passwordless login, needed for hardware-in-the-loop
# testing) plus AGL's agl-ci build tuning. Colon-joined whenever CI=true - never part of
# ci/build-matrix.yaml's features: column, never part of a plain local build.
kas_ci_includes() {
  if [ "${CI:-}" = "true" ]; then
    printf ':build/ci-kas/ci-only.yml'
  fi
  if [ -n "${AGL_PIN_REPO:-}" ]; then
    printf ':%s' "$(kas_pin_fragment)"
  fi
}

# Repo under test: AGL_PIN_REPO (e.g. meta-agl) at AGL_PIN_SHA from AGL_PIN_URL (fork PRs: the fork).
# Written next to ci-only.yml, appended last so it overrides agl-ucb's branch with the exact commit. The url (a fork for a fork
# pull request) goes under repos:. The commit is also given under overrides:, because kas/pins.yml of agl-ucb pins meta-agl-demo
# and meta-agl-devel with overrides: and kas applies overrides: last, so a plain repos: commit would lose against that pin and the
# run would build the pinned commit instead of the pull request (tested with kas 5.5). meta-agl is not pinned there.
kas_pin_fragment() {
  cat > "$TREE/build/ci-kas/layer-pin.yml" <<YAML
header:
  version: 22
repos:
  $AGL_PIN_REPO:
    url: $AGL_PIN_URL
    branch:
    commit: $AGL_PIN_SHA
overrides:
  repos:
    $AGL_PIN_REPO:
      commit: $AGL_PIN_SHA
YAML
  printf 'build/ci-kas/layer-pin.yml'
}

kas_runtime_args() {
  # kas-container's own arg parser expects `--runtime-args VALUE` as two separate words
  # (space-separated argv entries - confirmed from its source: `case "$1" in
  # --runtime-args|--docker-args) ... "$2"; shift 2`), NOT `--runtime-args=VALUE`. Each
  # VALUE here must itself be one word (no spaces) since callers expand
  # $(kas_runtime_args) unquoted - an embedded space inside VALUE would get word-split
  # too, breaking the `-v host:container` pairing into a 3rd/4th stray argv entry.

  # kas-container's own script only adds `--security-opt label=disable` for the podman
  # engine (see its `case "${KAS_CONTAINER_ENGINE}"` block) - never for docker, even when
  # the Docker daemon itself has SELinux enabled (`"selinux-enabled": true` in
  # /etc/docker/daemon.json - a real, seen-in-practice workstation config, not hypothetical,
  # see WIP.md "round 12"). Without it, SELinux denies the container's bind-mounted access
  # to /work at the kernel level, surfacing as a plain `PermissionError: [Errno 13]
  # Permission denied: '/work/build'` from kas - Unix owner/group/mode all look fine, so
  # this is easy to misdiagnose as a UID mismatch. Harmless no-op everywhere else (plain
  # Docker without SELinux ignores it; podman already gets it from kas-container itself, so
  # this is just a redundant duplicate there, not a conflict) - always emitted.
  printf -- '--runtime-args --security-opt --runtime-args label=disable '

  if [ -n "${AGL_SSTATE_DIR:-}" ]; then
    mkdir -p "${AGL_SSTATE_DIR}" 2>/dev/null || true   # for local use; the runner container cannot enter CACHE_DIR, deploy.sh made it
    # kas-container only forwards a fixed explicit set of env vars into the container
    # (KAS_WORK_DIR, USER_ID, TERM, ...) - AGL_SSTATE_DIR itself needs -e too, or
    # ${AGL_SSTATE_DIR} stays unexpanded in local.conf despite kas's `env:` passthrough
    # declaration (that only affects BB_ENV_PASSTHROUGH_ADDITIONS for task shells, not
    # whether the value reaches the container process at all).
    printf -- '--runtime-args -v --runtime-args %s:%s --runtime-args -e --runtime-args AGL_SSTATE_DIR=%s ' \
      "${AGL_SSTATE_DIR}" "${AGL_SSTATE_DIR}" "${AGL_SSTATE_DIR}"
  fi
  if [ -n "${AGL_DL_DIR:-}" ]; then
    mkdir -p "${AGL_DL_DIR}" 2>/dev/null || true
    printf -- '--runtime-args -v --runtime-args %s:%s --runtime-args -e --runtime-args AGL_DL_DIR=%s ' \
      "${AGL_DL_DIR}" "${AGL_DL_DIR}" "${AGL_DL_DIR}"
  fi
  if [ -n "${AGL_MIRROR_URL:-}" ]; then   # a URL: forwarded, not mounted
    printf -- '--runtime-args -e --runtime-args AGL_MIRROR_URL=%s ' "${AGL_MIRROR_URL}"
  fi
  if [ -n "${AGL_HASHSERV_RW:-}" ]; then
    printf -- '--runtime-args -e --runtime-args AGL_HASHSERV_RW=%s ' "${AGL_HASHSERV_RW}"
  fi
  if [ -n "${AGL_HASHSERV_UPSTREAM:-}" ]; then
    printf -- '--runtime-args -e --runtime-args AGL_HASHSERV_UPSTREAM=%s ' "${AGL_HASHSERV_UPSTREAM}"
  fi
  if [ -n "${AGL_SITE_CONF:-}" ]; then
    printf -- '--runtime-args -v --runtime-args %s:/work/build/conf/site.conf:ro ' "${AGL_SITE_CONF}"
  fi
  # kas takes the invocationId of its SLSA provenance statement from CI_JOB_URL (a GitLab variable name). kas-container does not
  # forward it, so a release build sets it to the URL of the workflow run and it is passed in here (proven in CI on 2026-11-23).
  if [ -n "${CI_JOB_URL:-}" ]; then
    printf -- '--runtime-args -e --runtime-args CI_JOB_URL=%s ' "${CI_JOB_URL}"
  fi
}
