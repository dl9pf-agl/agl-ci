# 13 Layer CI engine

*Read this if you maintain the CI of a layer repo, the matrix or the engine, or a CI run is red or empty.*

Status: **in use** with real kas and bitbake: `meta-agl` builds on the trusted host (warm build 26-27 min, cold `agl-image-minimal` about 4h28), `meta-agl-demo` and `meta-agl-devel` have their first cold builds running (2026-10-29). Fork pull requests have not been run end to end yet.

## Origin
Imported from the monolithic AGL CI repo (`ci/scripts`, `kas/ci-only.yml`, `kas/_validate-base.yml`) instead of writing a
new planner: its matrix schema, tiers and checks were already in use. GitLab files of the original (`ci/gitlab`) are not
imported yet (they still call `make`); the matrix and scripts are forge-independent, so only a thin adapter is missing.

## The reusable workflow and its caller
`.github/workflows/layer-ci.yml` is called by the layer repos, pinned by full SHA. Inputs: `repo` (repo under test, scopes
the downstream chain), `tier` (default: derived from the event), `kas_exec` (`kas-container` | `kas`), `ucb_ref` (agl-ucb
ref to build with, default branch when empty; use it to test an agl-ucb branch before merging), `mode` (`build` by default, `fetch`, `drill`, `drill-mirror`; chapter 15). The builder image is
pinned in `ci/builder.digest` and verified (`scripts/verify-release.sh`) in the `matrix` job. Bump the digest after every
published builder (digest in the `publish` job log of the `images` run on `main`).

**The caller needs almost no inputs.** `layer-ci.yml` takes the repo under test from `github.event.repository.name` and the tier of a
manual run from the event's own input (`inputs.tier || github.event.inputs.tier`). **The mode is the exception:** the default `build` of the
reusable workflow is not empty, so it always wins over the event's input, and a caller that offers a `mode` choice in its `workflow_dispatch`
must pass it on: `with: mode: ${{ inputs.mode || 'build' }}` (meta-agl always did; meta-agl-demo and meta-agl-devel since 2026-11-02, before
that a dispatch with `mode=fetch` started a full build there). A caller is the triggers plus one `uses:` line pinned by commit.

## Layout
- **Build tree** = a checkout of `agl-ucb` (kas fragments, `kas/pins.yml`). kas clones `meta-agl`, `meta-agl-demo`
  and `meta-agl-devel` into it (`url:`/`branch:` in `agl-ucb/kas/base.yml`), exactly as on a developer desk. `agl-ucb`
  stays the single source of kas configuration and pins; layer repos do not carry base/machine/pins files.
- **Repo under test** = env `AGL_PIN_REPO`, `AGL_PIN_URL` (fork URL for fork PRs), `AGL_PIN_SHA`. The engine writes
  `<tree>/build/ci-kas/layer-pin.yml` (`url`, `commit`, `branch:` cleared) and appends it last to the kas chain, so kas
  builds exactly that commit and nothing is reset to a branch tip. The `matrix` job first runs `ci/scripts/checkout.sh`
  (`kas checkout` of `base.yml` + `pins.yml` + the pin) so the `ci/build-matrix.yaml` files exist before the matrix is computed.
  `pins.yml` in agl-ucb pins the external layers only. `meta-agl`, `meta-agl-demo` and `meta-agl-devel` float on the tip of their
  branch, and the repo under test is pinned by the generated fragment.
- **Engine** = `agl-ci/ci/scripts` (+ `ci/kas/*.yml`, staged into `<tree>/build/ci-kas/` at run time because kas needs
  them inside the work dir).
- `AGL_TREE` selects the tree (default: current directory).

### Pin of the repo under test
The repo under test is pinned by a generated fragment (`layer-pin.yml`): the url (a fork for a fork pull request) under
`repos:` and the commit under both `repos:` and `overrides:`. The `overrides:` entry is required because agl-ucb's `kas/pins.yml`
pinned `meta-agl-demo` and `meta-agl-devel` with `overrides:` (kas applies those last; they float now, but the entry stays as defence
in depth for any repo that gets pinned again); without it a pull request of those repos checked out the pinned master instead of itself, found no matrix and went green without building (seen on the first demo and devel
pull requests, tested with kas 5.5). The `matrix` job now fails when `tree/<repo>` is not at the commit under test, and warns when
the matrix is empty.

## Matrices
Each layer repo has `ci/build-matrix.yaml` with only its own images (schema: header of `_matrix.py`; tiers
`push-pr | nightly | release | dispatch`, per-machine tier overrides). `needs: [<repo>]` declares the dependency chain
(demo needs meta-agl, devel needs demo). With `AGL_SCOPE=<repo>` a run covers that repo plus every repo that needs it
(transitively), so a `meta-agl` change also runs the downstream images; a `meta-agl-devel` change runs only devel.
Without `AGL_SCOPE` all repos in the tree are included (nightly). The nightly of `meta-agl` therefore already covers the
images of demo and devel; their callers have no schedule of their own.

### Shared names (`ci/matrix-defaults.yaml`)
What every repo would repeat lives in agl-ci, next to the engine and pinned with
it: `machine_sets` (`ci` = qemux86-64, qemuarm64, raspberrypi5, sparrow-hawk) and `tier_presets` (`dispatch`, `nightly`, `gate`
= pull request gate on qemux86-64 plus nightly on every machine, `nightly-x86`). An image says `machines: ci` and `tiers: gate`
and lists only what differs (an explicit machine list, an explicit tiers list, or a `{tiers: [...]}` on one machine entry
override the names). An unknown name is an error. The expansion is identical to the spelled-out form (checked for the demo and
devel matrices: same 38 entries).

### Floating layers and the written-out pin
`meta-agl`, `meta-agl-demo` and `meta-agl-devel` float on the tip of their branch; a
meta-agl run therefore builds the current heads of demo and devel (a real integration test of the chain). What a run resolved to
is not lost: `ci/scripts/resolved-pins.sh` prints the commit of every repo of the tree in the format of agl-ucb's `kas/pins.yml`
(offline, through `kas for-all-repos`), and the `matrix` job puts it in the job summary. **A release needs this written-out pin**:
build it with `kas/base.yml:...:resolved-pins.yml` in place of `kas/pins.yml`, and store the file with the release (bundle,
M17/M20). Tested: with the file alone a tree moved to older commits was brought back to exactly the recorded commits, offline.
The commits must be on the declared branch (`base.yml` says `branch: master`); a commit that is not on it makes kas fetch.

### Build exactly one entry (throw-away branch)
A dispatch builds all entries of a tier, and the tiers are fixed (`push-pr`, `nightly`, `release`, `dispatch`). To build one image, or one image on
another machine, push a throw-away branch of the layer repo whose `ci/build-matrix.yaml` gives that one entry `tiers: [push-pr]` (no entry of the demo and
devel matrices uses `push-pr`, so it is the only one), then `gh workflow run ci.yml -R <org>/<repo> --ref <branch> -f tier=push-pr -f mode=build`. The run
uses the workflow and the matrix of the branch. Check beforehand with the loader (`AGL_TREE=<tree of the three repos> AGL_SCOPE=<repo> python3
ci/scripts/_matrix.py --json push-pr` must print exactly that entry) and delete the branch afterwards. A push to a branch without a pull request starts nothing.
Used on 2026-11-04 for the KVM demo on qemuarm64 (1 h 17 min, then 39 min for the rebuild).

### yocto-check-layer
It is not part of `validate.sh` and not part of the matrix: the job `check-layer` of `layer-ci.yml` runs it once per workflow run, in parallel with the
`build` jobs, against the bare oe-core config (no machine, features or target). Its job log is the full output of the tool, test by test; before this it ran inside
every matrix entry (about 13 minutes each time). The required check `result` waits for both.
`check-layer.sh` checks `meta-agl/meta-agl-core` by default. `check_layers.default` in a repo's matrix adds
layers to that default for every run in scope. The demo and devel matrices list their layers (so `CHECK_LAYERS=all` and
`CHECK_LAYERS="..." ci/scripts/check-layer.sh` can check them) but keep `default: []`: **not active** until the layers pass; see M19.

## Executing kas
`KAS_EXEC=kas-container` (default): `kas-container` with `KAS_CONTAINER_IMAGE` (the signed builder, by digest) and
`KAS_CONTAINER_ENGINE` (default `docker`); `KAS_EXEC=kas`: `kas` in the current environment (e.g. inside the signed runner
image, which contains kas and the Yocto host tools). Everything goes through `kas_run` in `_kas_runtime_args.sh`.

**Shallow clones.** In CI (`CI=true`) `kas_run` sets `KAS_CLONE_DEPTH=1`: kas fetches only the pinned commit (or the tip of the
branch of a floating layer) of each repository, a few MB instead of hundreds. Tested on 2026-12-10: all 21 pinned repositories
of agl-ucb allow `git fetch --depth 1 origin <commit>`. It is off outside CI (a developer keeps the history) and off with
`AGL_GIT_MIRROR` or `KAS_PREMIRRORS` (chapter 15: the mirror is plain HTTP and cannot serve a shallow request; `fetch.sh` unsets `AGL_GIT_MIRROR` but keeps `KAS_PREMIRRORS`, which is why both count; the fallback of `kas_checkout`
without the mirror is shallow again). A value set by the caller wins, `KAS_CLONE_DEPTH=0` asks for full clones. kas skips its
check "does the branch contain the commit" on shallow clones. Test: `ci/scripts/clone-depth_test.sh`.

`mode` input: `build` (default) or `drill` (chapter 15); `pull_request` always runs `build`.

## Release mode
`release.yml` (chapter 19) reuses `ci/scripts/build.sh` for the images of the tier `release`: with `AGL_RELEASE=1` the script builds with
`kas build --provenance mode=min --target <target>`, then runs `release-collect.sh` in a container on the sidecar's Docker daemon (as root, because the
cache directory is not reachable from the runner) to copy the files of the image into the host's `staging/release/<branch>/<version>/`. The matrix job
copies the release pins file over `kas/pins.yml` in its throw-away tree and takes the images of **all** layer repos (no `AGL_SCOPE`). Every other caller leaves
`AGL_RELEASE` unset and the script behaves as before (`release-build_test.sh` proves it).

## Build artifacts are off
Since 2026-11-18 the `build` job uploads no workflow artifact: the `upload-artifact` step in `layer-ci.yml` is commented out, and
`ci/scripts/build.sh` no longer copies `tmp/deploy/images` (and `sdk`) into `build/artifacts`. Reason: 232 GB of images and logs
(Flutter and Qt demo images about 2 GB each) in 18 days on a plan with a storage allowance only for public repositories. The
images stay in the sstate and in the build directory of the runner; the validate and fetch results (`validate-results`,
`fetch-results`) are no longer attached to the run either, so a failed fetch shows only the last three lines of its log in the
job log. To revive: remove the `# ` prefix of the step and of the copy in `build.sh` (both carry a note), and set the nightly
`retention-days` to 7 days (done in the commented step).

## Nightly publishing (2026-11-25)
Nightly images bypass GitHub Actions storage entirely instead of reviving it: `AGL_NIGHTLY=1` (set by `layer-ci.yml`'s `build`
job for the nightly tier only) makes the step `collect` (`ci/scripts/collect.sh`, after the build and the scan step) call
`ci/scripts/nightly-collect.sh` (same root-in-a-container arrangement as `release-collect.sh`, same cache-directory permission
reason). It builds the image folder in the hidden `NIGHTLY_STAGING/.<date>.partial/` and then moves it, in one rename, to
`NIGHTLY_STAGING/<date>/<repo>/<machine>/<target>/`. So an image is public as soon as its own build is done (2026-11-26: a test
lab waits for it; before, the run was published as a whole, when the slowest image was done). The folder holds everything of one
image: its files, the kernel and boot files, `report-trowl/`, `report-vulnscout/`, `build.toml` (repo, commit, run address, builder image), `resolved-pins.yml` (the commit of every repo of the tree the image was built from, in the format of `kas/pins.yml`; use it in place of `kas/pins.yml` to rebuild, see chapter 15 M20), `<target>-<machine>.kas.yml` (below) and
`<target>.SHA256SUMS`. The job `nightly-finalize` writes `<date>/COMPLETE` once every build job of the run succeeded; a run with a
failed image publishes the others and never gets the marker. The download server pulls every minute
(`kit/release/run.sh nightly`) and then points the link `nightly/latest` at the newest run that has at least one image
(`kit/release/latest-nightly.sh`; the run may still be building or lack a failed image). **A consumer (LAVA) takes the full URL of the image folder, waits until the sums file is there
and verifies the files against it, and retries if that fails.** No signing: the sums file only says that a download is whole.
Inside each image folder the step creates an empty `lava-report/`, owned by uid 1001 on the builder: the place for the
results of a LAVA test of that image. It is made after the sums were taken, so the sums file does not list it. The download
server pulls it like any other folder, and the web server shows it.
Served at the download server's top level, `/nightly/<date>/...` (own nginx location, own mount in `kit/mirror/run.sh`, kept
apart from `/staging/`'s "waiting for a signature" meaning). Pruned after `NIGHTLY_KEEP_DAYS` (default 7) by
`kit/release/cleanup-nightly.sh`, same cron file; the builder's own copy goes after 7 days by `kit/prune-builder.sh` (cron, chapter 15), as do a staged release and an
abandoned `.partial` directory (4 days). `<repo>` is the repository that **owns the image** (the matrix entry's `repo`, passed as
`IMAGE_REPO`), not the repository whose cron started the run: the nightly of meta-agl also builds the images of meta-agl-demo and
meta-agl-devel.

## The kas file of an image (2026-11-26)
After a nightly or release build, `build.sh` writes `<target>-<machine>.kas.yml` next to the image (`kas dump --resolve-refs
--resolve-local`): all fragments merged into one file, a commit for every repository, the target named. To build the same setup
elsewhere, in an empty directory (the builder image is in `build.toml` of a nightly):
```bash
KAS_CONTAINER_IMAGE=<builder> kas-container build <target>-<machine>.kas.yml
```
It is the **same setup, not a bit-identical image**: time stamps, sstate reuse and `${AUTOREV}` recipes (the databases of the
scanners) are outside it. It carries no cache, mirror or hash server settings, so a first build fetches from upstream and runs cold
(many hours). It keeps the CI settings that change the image, among them **`agl-devel`: a login without password**. Do not ship
such an image.

## Scans: trowl in the build, vulnscout beside it (2026-11-26)
Two independent scanners write a report next to every image of the nightly and release builds. Neither fails a build: the reports
are what we want, so a scan failure is a warning. Both report directories sit in `tmp/deploy/images/<machine>/`, and both collect
scripts (`release-collect.sh`, `nightly-collect.sh`) carry them along as plain directory copies; the release one also lists every
file in the per-image `SHA256SUMS`, so the reports are signed with the release.

| | report directory | where it runs | switch |
|---|---|---|---|
| trowl | `report-trowl/<image>/` | inside the bitbake build (class `trowl` of meta-trowl), no docker | `AGL_TROWL=1` adds `kas/feature/trowl.yml` |
| VulnScout | `report-vulnscout/` | workflow step `scan (vulnscout)` on the runner, after the build, outside of kas-container | `AGL_VULNSCOUT=1` |

**trowl.** `kas/feature/trowl.yml` (in meta-agl, pointer in agl-ucb, commit of meta-trowl pinned in agl-ucb's `kas/pins.yml`) adds
meta-trowl and OE-Core's `core/yocto/sbom-cve-check` fragment and sets `TROWL_REPORT_DIR = "${DEPLOY_DIR_IMAGE}/report-trowl"`.
`_kas_runtime_args.sh`'s `kas_extra_includes` adds the feature when `AGL_TROWL` is set. The class scans each finished image with the
SBOM of the fragment; trowl itself is a native recipe built from checksummed downloads, so there is no docker, no cosign and no
registry pull. The scan only warns when it fails (a failed `debugfs` showed as a warning). What can still fail the build is fetching
its inputs: `trowl-native` is a build dependency of every image, and the two CVE database recipes of the OE-Core fragment clone
`github.com` with `SRCREV = AUTOREV`. A temporary wrapper in `meta-agl-bsp/trowl/` works around a PATH gap of the class (it does not
put `/sbin` of the native components on the scan PATH, where `debugfs` lives); remove it when meta-trowl fixes that.
Because meta-trowl is a repo of the build, `release-check.py` needs it in the release pins file: it is, because
`prepare-release.sh` locks every `kas/feature/*.yml` of agl-ucb.

**VulnScout** (`github.com/savoirfairelinux/meta-vulnscout`) runs from the runner, for a security reason: its own bitbake task
(`vulnscout_ci`) calls `docker` from inside the task, which would hand the untrusted build environment the sidecar's Docker
daemon (chapter 05: with the default privileged sidecar, a job that reaches it can read the raw host disk via a nested privileged container). So CI never
inherits the `vulnscout` bbclass. `AGL_VULNSCOUT=1` picks a different kas fragment depending on `CI`: with `CI=true`,
`kas/local/vulnscout-sbom.yml` (plain `create-spdx`, no docker); without it (a developer's workstation), `kas/local/vulnscout.yml`
(the full bbclass, safe there because it is the developer's own daemon). The workflow step `scan (vulnscout)` then runs
`ci/scripts/vulnscout-scan.sh` against that SPDX file with the pinned `VULNSCOUT_IMAGE` (`docker/pins.env`, digest-pinned: a plain
Docker Hub image, no keyless-signing identity to verify). The step has `continue-on-error: true`. It must come before the
`collect` step, which takes the report along; that is why `collect.sh` is a step of its own and not part of `build.sh`.
`VULNSCOUT_MATCH_CONDITION` (a shell variable of `vulnscout-scan.sh`, default `"cvss >= 11"`) is the severity bar; CVSS caps at 10.0,
so the default never matches and the scan still writes every report (all six built-in templates). A tier that wants a real bar sets
it, e.g. `cvss >= 9.0 and affected == true`; the step is report-only whatever the bar is.

Untested together: `AGL_TROWL` and `AGL_VULNSCOUT` in one build (both want an SPDX file of the image; the names may collide).

## Trust rules
### Tier and pool
The tier decides which matrix entries run and, once release and nightly jobs have their own runner pool and artifact
share, where the job runs and what it may write. For `pull_request` events the workflow file, including the caller's
`tier:` input, comes from the pull request, so the caller cannot be trusted. The matrix step therefore forces
`tier=push-pr` for every `pull_request`; the other tiers only come from `push`, `schedule`, `release` and maintainers'
`workflow_dispatch`.

The same rule picks the runner pool (chapter 05, "Pools"): the matrix step sets `pool=agl-fork` when the event is a
`pull_request` whose head repository is not the repository itself (a fork, or a deleted fork, so it fails closed), and
`pool=agl-pr` for everything else; the build job uses it in `runs-on`. It is decided from the event in the pinned
workflow, never from a caller input, so a pull request cannot pick the pool through the inputs of our workflow. **Limit:** a
fork's workflow file is the fork's own; it does not have to call our workflow and could name the label `agl-pr` in its own
`runs-on`. Two things stand in the way: the approval policy `all_external_contributors` (a maintainer must approve the run and read the
workflow change), and, from the runner image that carries it, the job-started hook of the trusted hosts, which refuses any pull request
whose head repository is not the repository itself before a step runs (chapter 05, "Security notes").
**Tested with an outside contributor (2026-11-19, meta-agl#21 from an account that is not a member of the organisation):** the run was held with
`action_required` and no job until a maintainer clicked "Approve and run workflows" (GitHub's gate, the approval policy above). Then `matrix` ran on
a hosted runner, and `build` and `check-layer` asked for `self-hosted,agl-fork` and ran on the untrusted host only, never on `agl-pr`. The build log
names only `kas/local/hashserv-upstream.yml` (the read-only hash server), no `hashserv-rw.yml`. The warm gate (`agl-image-minimal` on qemux86-64)
ended `success` in 11 minutes (sstate 99% match), `check-layer` in 15. A second gate, the job `approve` with the environment `agl-ci-build`
(required reviewers), waited as designed, but it asked the same maintainer twice; it is commented out in `layer-ci.yml` since agl-ci#76, with the
steps to enable it again. **Note for contributors:** the web page of a fork opens the pull request against the fork itself by default; the base
repository must be set to the upstream repository.

### The matrix file is untrusted input
The `ci/build-matrix.yaml` of a pull request is untrusted input (a fork can change `ci/build-matrix.yaml`). It cannot choose the pool,
the tier or the mode, but its values reach kas file paths, shell strings of the build job and artifact paths. `_matrix.py`
therefore checks every repo's file when it loads it and fails the `matrix` job, before anything is built, on: a target, feature,
machine or repo name that is not a plain name (`[A-Za-z0-9._-]`, no `..`, no leading dash), a tier outside
`push-pr|nightly|release|dispatch`, a non-boolean `sdk` or EULA flag, a `check_layers` path that is absolute or contains `..`,
more than 128 expanded entries (GitHub's own limit is 256 matrix jobs), and an entry on a machine that needs an EULA in the tier
`push-pr` (a pull request never accepts an EULA). `ci/scripts/_matrix_test.py` holds the cases, runs in the lint job, and was
checked to fail against the code before this change. What a hostile matrix can still do is build chosen images on the pool of its
trust level, which the pull request's own recipes can do anyway.

## Pitfalls found in the layers (2026-10 / 11)
**kas puts `MACHINE` last.** kas writes the `local_conf_header` entries of a configuration in the alphabetical order of their keys (`sorted(...)` in
`Config._get_conf_header`, kas 5.5) and `MACHINE ??= "<machine>"` after all of them. An `include something-${MACHINE}.inc` in a feature file is therefore
expanded while `MACHINE` is still empty, and since it is an `include` and not a `require` the missing file is skipped without a message. Classic AGL
(`aglsetup.sh`) sets `MACHINE` first, so the layers work there. Affected: **meta-agl-xen** (`agl-xen-${MACHINE}.inc`, so the x86-64 guest hook is never read, and
`mc-conf-default-${MACHINE}.inc`, so the Raspberry Pi 4 and 5 settings are skipped) and **meta-agl-kvm-demo** (`agl-kvm-${MACHINE}.inc`; it had no hook file at all).
A place where `MACHINE` is known: a multiconfig file (`bitbake.conf` parses it after `local.conf` and before the machine conf, so `MACHINE` is still the host's)
and any recipe. meta-agl-kvm-demo now reads the guest-machine hook there (meta-agl-demo `05f69e1`); tested with real bitbake on a test layer in kas's file
order: host recipe and guest store were both `virtio-aarch64` before, both `qemux86-64` after. Do not put a fix in the kas files: they must stay valid for any layer.

**KVM demo: aarch64 host.** The layer defaults the guest machine to `virtio-aarch64` and no other virtio machine exists. On `qemux86-64` that is an x86-64 host
with an aarch64 guest (a whole second world cross-built, 10 to 13 hours, `Sstate summary` 65% every night); with the hook the guest is `qemux86-64` and the build
runs 5 h 34 min and then fails in `install_guest_images` of `agl-kvm-demo.bb`, which does not find the guest image under that name. The matrix therefore builds
the KVM demo on **qemuarm64** (host and guest aarch64): 1 h 17 min the first time, 39 min the second, `Wanted 11529 Local 11519 Missed 10 (99% match)`. The
x86-64 variant is shelved.

**Xen test image.** Skipped (`tiers: []` in the devel matrix) since the x86-64 failure of the same kind (guest `virtio-aarch64` on an x86-64 host, `do_rootfs` after 6 h).
A test of the Xen test image on **raspberrypi5** (2026-11-04, throw-away branch, run 41896612448) succeeded: 1 h 36 min, 12129 tasks all succeeded, `Sstate summary` 91% match, image artifact 1.7 GB. But the build used the generic `rpi-u-boot-scr` and not `xen-rpi-u-boot-scr`: the Raspberry Pi 5 settings of `mc-conf-default-raspberrypi5.inc` were skipped, as the ordering problem above predicts. The image contains Xen (`xen-4.21.0`) but not the Xen boot setup; fixing the hook in the layer and a boot test on hardware are open.

**Reading the `Sstate summary`.** `Wanted W Local L Missed M`: `L/W` is the share restored from the cache. Cached images show 99% (minimal, Flutter demo; a rebuild of
the KVM demo). A low value that repeats night after night, with the same `Missed` number, means objects that are never stored or never match: look at the
architecture of the second configuration first. The live job log lags by up to an hour or two; the full log is complete when the job ends.

## Cancelling a run
A normal cancel (`gh run cancel`, the Cancel button) stops a job on our runners within about 20 seconds, **unless the `if:` of the job uses `always()`.** GitHub does not cancel such a job: it runs to its natural end and finishes with its own result, while the run as a whole shows `cancelled`. That was the cancel problem of 2026-10-27 and 2026-11-18: the `build` and `check-layer` jobs of `layer-ci.yml` had `if: always() && ...` (so that they run when `approve` is skipped), and a cancel changed nothing for them. They use `if: ${{ !cancelled() && ... }}` now. The job `result` keeps `always()` on purpose: it reports the outcome of a cancelled run and is short. On a cancelled run it ends `failure` (not `cancelled`, a job cannot end itself as cancelled) and that is wanted: a required check that is skipped counts as passed for the ruleset, so a cancelled run, in which nothing was built, would look mergeable.

Measured on 2026-11-19 (cancel lab, throw-away branch `test/cancel-lab` of agl-ci): three jobs that only sleep, without `if`, ended `cancelled` about 20 seconds after the cancel, also the one that ran `docker run` in the sidecar, with and without `--init`, and the `if: cancelled()` step ran. In a test of two jobs after a short one, the job with `if: always() && ...` was still running 4 minutes after the cancel, the one with `if: ${{ !cancelled() && ... }}` ended `cancelled`. Two real warm gates (meta-agl, runs 44560280598 and 44562136213) ran 36 and 44 seconds past the cancel and ended `success`; the log of the runner showed no cancel message for them. With the fix pinned in meta-agl (agl-ci `589330e`), a warm gate (run 44598287750, 2026-11-19) was cancelled 5 minutes into the job `check-layer`: the job ended `cancelled` 19 seconds after `gh run cancel`, the run showed `cancelled` and the required check `result` reported `failure`, as intended. The job `build` of that run had finished before the cancel (a warm gate takes only a few minutes).

**Cancel of a running bitbake build (2026-11-20, meta-agl run 44767959861: manual run with tier `push-pr` and mode `build` on a trusted host, normal `gh run cancel`, no `force-cancel`).** The step `build` had run for 83 seconds, and the log showed `Running setscene task 3400 of 3537` (bitbake restoring tasks from the sstate), when the cancel was requested. The job log shows `The operation was canceled.` 14 seconds later, then the runner terminating the orphan processes `bash`, `kas-container` and `docker`. The jobs `build` and `check-layer` ended `cancelled` 19 and 18 seconds after the request (steps `build` and `yocto-check-layer` `cancelled`, post steps `success`), the whole run was over after 34 seconds, and `result` reported `failure`. Limits of the test: bitbake was restoring from the sstate, not compiling; only one `build` job was in the matrix; the log does not show whether the nested container and its bitbake processes exited before the sidecar of the slot was removed (the host was not checked).

**Second measurement (2026-12-06, meta-agl run 47604127319, same setup, pinned agl-ci `4d1909b`, no approval gate: the environment `agl-ci-build` has no required reviewers).** Cancel requested at 03:40:38 during the `build` step (about 80 seconds in); `check-layer` and `build` ended `cancelled` after 18 and 20 seconds, `nightly-finalize` did not start, `result` ended `failure` as described above. A read-only check on builder[new] a few minutes later: the slots 1 and 2 (runner and sidecar containers) had been recreated within seconds of the cancel, slot 3 (lint) was untouched, no runner worker and no job container was left, 0 dangling volumes.

A push to a pull request branch cancels the run in progress of that branch (concurrency group). Until the fix, that did not apply to the build jobs, which ran on; with it, a push throws away the running build of the previous commit (finished tasks stay in the sstate).

`force-cancel` (`gh api -X POST repos/<org>/<repo>/actions/runs/<id>/force-cancel`) remains for a runner that hangs: the runner container exits, `run-loop.sh` removes the sidecar and the slot registers again about 25 minutes later (the stale offline registration is removed with `gh api -X DELETE orgs/<org>/actions/runners/<id>`). A job with `always()` needs it, so do not add `always()` to a job that must stay cancellable; use `!cancelled()`.

## Job time limit
The `build` job has `timeout-minutes: 2880` (48 h; it was 10 h, then 24 h, which left about 2 h of margin for a cold Flutter demo image next to a second cold build). The first build of an image on an empty cache is cold: `agl-image-minimal` took
about 4h28 (268 min), and two cold demo images (`agl-ivi-demo-flutter`, `agl-ivi-demo-qt`, built side by side on the two slots of the trusted host)
did not finish in the former 10 h and were cancelled. Tasks that finished are kept in the shared sstate, so a re-run resumes where
the cancelled one stopped and a warm build takes minutes. A job that hangs ties up a slot for the whole limit.

## Running on a desk
```
git clone https://github.com/dl9pf-agl/agl-ucb && cd agl-ucb
# the first engine run clones the layers via kas; for local edits see the agl-ucb README (--dev)
git clone https://github.com/dl9pf-agl/agl-ci ../agl-ci
AGL_TREE=$PWD CI=true ../agl-ci/ci/scripts/validate.sh --machine qemux86-64 --target agl-image-minimal
AGL_TREE=$PWD CI=true ../agl-ci/ci/scripts/check-layer.sh      # yocto-check-layer, once per run in CI
AGL_TREE=$PWD CI=true ../agl-ci/ci/scripts/build.sh    --machine qemux86-64 --target agl-image-minimal
```
`validate.sh --verbose` prints the configuration, the output of every check live in a collapsible log group (`::group::`) with its
command and duration, a `::error` annotation for a failed check, the last 40 lines of a failed check repeated outside its (collapsed) group, and a summary table at the end; without the flag only
`running` / `PASSED` / `FAILED` lines appear and the output goes to `build/validate-results/<check>.log`. `layer-ci.yml` passes
`--verbose` in the `validate` step (one flag on one line, with a comment): delete it to quiet the job log again. Addresses (mirror,
hash server) are shown as `set` or `unset`, because the job log of a public repository is public. Tested by
`ci/scripts/validate_test.sh` (run by `scripts/lint.sh`): the output of both modes, exit status, annotation; not tested: a full
run in a job. A caller picks the change up when it moves its pin of `layer-ci.yml`.
To test local layer changes use the opt-in dev mode of agl-ucb (`kas/local/dev.yml`, `scripts/aglsetup.sh --dev`): kas then
never resets the layer clones. To build a specific commit set `AGL_PIN_REPO/URL/SHA` as above.
`CI=true` adds `ci-only.yml` (passwordless login for HIL tests, buildhistory, CI tuning). Cache: `AGL_SSTATE_DIR`,
`AGL_DL_DIR` (existing fragments in `agl-ucb/kas/local`); the kit sets both on the runner (chapter 05, "Shared cache"). `kas_runtime_args` mounts the directories at the
same path into the kas container and forwards the variable; `kas_extra_includes` adds the fragment of every variable that is set: the two cache directories, `AGL_MIRROR_URL` (`mirrors.yml`) and the hash server variables (chapter 14).

## Changes against the original
Tree root and matrices are parameters instead of the repo root; one `kas_run` instead of three `kas-container` call
sites; `recipe-lint` and the check-layer paths follow the repos in scope; the GitLab generator is left out.
