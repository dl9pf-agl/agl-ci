# 03 Image build and reproducibility

*Read this if you bump a pin, reproduce an image digest or debug the image build.*

Three images: `builder` (the Yocto build tools), `runner` (builder plus the GitHub runner) and `lava` (the small agent that tests
nightly images on a LAVA lab, chapter 21).

Status: builder reproducibility **tested locally** (two cold `--no-cache` builds, identical OCI archive); the CI run and the runner image are **in use** (`images.yml` green on `main`; the hosts run the pinned runner digest).

## Pins
`docker/pins.env` and `docker/requirements.txt` are the only inputs reviewers edit:
GitHub runner version + sha256, BuildKit image digest (and, only when Debian is pinned, base image digest and snapshot),
cosign release; Python packages are hash-locked (`pip install --require-hashes`). The `lava` image has its own two lists,
`docker/lava/requirements.txt` (one hash per package: the file the image installs; how to update: in its header) and
`requirements-build.txt` (the build tool for the one package that comes as source), and takes releng-scripts at `RELENG_COMMIT`.

## Debian: latest, or pinned
| | Latest (default since 2026-11-30) | Pinned (`BASE_DIGEST` and `SNAPSHOT` set in `docker/pins.env`) |
|---|---|---|
| base image | the tag `debian:trixie-slim` of that moment | that digest |
| apt | `deb.debian.org` and its security archive | `snapshot.debian.org/archive/debian/<SNAPSHOT>` |
| Debian fixes | arrive with the next build (daily run of `images.yml`) | only when somebody moves both pins |
| same digest from two builds | at the same time: yes | at any later time: yes |

Every image runs `apt-get dist-upgrade`, so all packages, those of the base image too, are the newest apt offers.
Why latest: moving pins by hand is a permanent chore, and a forgotten pin keeps known flaws (decision in chapter 02). What it
costs: a published digest **cannot be rebuilt later**; what an image contains is recorded in its signed SBOM.
Two things "latest" does not do: findings that Debian does not fix stay in the report, and **builds and hosts keep using the
image digests pinned in `ci/builder.digest` and `kit/runner.digest`** until those are moved.

## What makes two builds of the same moment identical
- `SOURCE_DATE_EPOCH` = last commit time; `rewrite-timestamp=true` on the OCI exporter clamps file mtimes.
- `PYTHONDONTWRITEBYTECODE`, `pip --no-compile`: no `.pyc` with embedded mtimes.
- Cleanup of logs, caches, `ldconfig` aux-cache, dpkg/debconf backups; fixed shadow `lastchg`.
- BuildKit provenance/SBOM attestations disabled in the build; added afterwards as cosign/GitHub attestations.

## Scripts
`scripts/build-image.sh` (build to OCI archive, print digest), `scripts/publish-image.sh` (push + digest check),
`scripts/sign-image.sh` (sign + SBOM + provenance), `scripts/smoke-image.sh` (start the built image the way consumers
do: builder through its ENTRYPOINT as root and uid 1000, the tools in builder and runner; for `lava` the agent, `lavacli` and
a rendered job, without network; `publish` needs the `smoke` job).
The workflow only calls them.

## Build locally
The same digest as a published one only when Debian was pinned in that commit.
```
git clone https://github.com/dl9pf-agl/agl-ci && cd agl-ci && git checkout <commit>
SOURCE_DATE_EPOCH=$(git log -1 --format=%ct) scripts/build-image.sh builder builder.tar   # prints digest
scripts/build-image.sh runner runner.tar builder.tar
scripts/build-image.sh lava lava.tar
```
Compare with `cosign verify` output or `skopeo inspect --raw docker://ghcr.io/dl9pf-agl/agl-ci/builder:<tag> | sha256sum`.

## Findings while getting to bit-for-bit
- Logs and `ldconfig` aux-cache written by `apt` differed between cold builds. A later `RUN rm` does not
  help: the file stays in the earlier layer. Cleanup must happen in the same `RUN` that creates the files.
- A second build with warm BuildKit cache is identical trivially; always test with `--no-cache`
  (`NO_CACHE=1 scripts/build-image.sh ...`). CI runners start cold.

## Known risks
- Debian publishing between copy a and copy b makes the blocking compare fail: run the workflow again.
- A new Debian package can break the build or a smoke test on any day, without a change of ours; nothing is published then
  and the pinned digests in use stay as they are. If it lasts, pin Debian (above).
- Non-deterministic package postinstall output breaks the compare every time. Fix: diff the two OCI layouts (`diffoci` or
  `skopeo`/`tar`), remove the source of variation.

## Maintenance

### Bump pins
Edit `docker/pins.env` / regenerate `docker/requirements.txt` (`pip-compile --generate-hashes`), open a PR.
CI builds twice and compares; merge only if green. The daily schedule builds, scans and publishes `main` again, with the
Debian of that day.

### Incidents
2026-10-22: builder published with `/entrypoint.sh` mode 0644 (`COPY` overwrote the 0755 placeholder); `kas-container`
failed with `exec /entrypoint.sh failed: Permission denied` on the runner. Reproducible and signed, but never started.
Added the `smoke` job; `COPY --chmod=0755`.
Compromised action/dependency: revert pin, rebuild, re-sign, advisory. Broken reproducibility: download both
artifacts of the failed run, diff layers (see "Known risks" above).
