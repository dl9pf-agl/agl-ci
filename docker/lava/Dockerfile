# check=skip=InvalidDefaultArgInFrom
# SPDX-License-Identifier: MIT
# agl-ci lava agent image (docs/manual chapter 21): the program that tests nightly images on a LAVA lab, and only what it needs:
# Python, lavacli, jinja2, the job templates of releng-scripts and lava/agent.py. No build tools, no GitHub runner and no Docker
# client, because the container that runs it holds a lab token.
#
# Reproducible: every input is pinned, so two builds give the same digest (the images workflow checks that). The pins:
#   BASE_DIGEST, SNAPSHOT, SOURCE_DATE_EPOCH, RELENG_REPO, RELENG_COMMIT  docker/pins.env, passed by scripts/build-image.sh
#   Python packages, with the sha256 of each file                         docker/lava/requirements*.txt
# Build context = repo root.
#
# Flow, in the order it is built:
#   1. Debian from a dated package snapshot
#   2. all packages upgraded to the snapshot, then Python and its venv module
#   3. the Python packages into /opt/lava, each checked against its hash
#   4. releng-scripts at one commit, then our agent and its image list
#   5. run as uid 1001 with the agent as the entry point
ARG BASE_DIGEST
FROM docker.io/library/debian@${BASE_DIGEST}
ARG SNAPSHOT
ARG SOURCE_DATE_EPOCH
ARG RELENG_REPO
ARG RELENG_COMMIT
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 PYTHONDONTWRITEBYTECODE=1

# apt from a dated snapshot (not deb.debian.org): same package set on every build.
RUN rm -f /etc/apt/sources.list.d/debian.sources \
 && printf '%s\n' \
  "Types: deb" "URIs: http://snapshot.debian.org/archive/debian/${SNAPSHOT}/" \
  "Suites: trixie trixie-updates" "Components: main" \
  "Signed-By: /usr/share/keyrings/debian-archive-keyring.pgp" "" \
  "Types: deb" "URIs: http://snapshot.debian.org/archive/debian-security/${SNAPSHOT}/" \
  "Suites: trixie-security" "Components: main" \
  "Signed-By: /usr/share/keyrings/debian-archive-keyring.pgp" \
  > /etc/apt/sources.list.d/debian.sources \
 && echo 'Acquire::Check-Valid-Until "false"; Acquire::Retries "5";' > /etc/apt/apt.conf.d/99snapshot

# First every package of the base image goes to the snapshot's version (dist-upgrade, see docker/builder/Dockerfile), then
# Python is installed; the downloaded packages, the package lists and logs are removed at the end.
RUN apt-get update -qq \
 && apt-get dist-upgrade -y --no-install-recommends -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
 && apt-get install -y --no-install-recommends ca-certificates python3 python3-venv \
 && apt-get clean && rm -rf /var/lib/apt/lists/* /var/log/* /var/cache/ldconfig/aux-cache /var/cache/debconf/*-old /var/lib/dpkg/*-old

# lavacli, jinja2 and what they need, in a venv of their own. --require-hashes: pip refuses any other file. --no-deps: only
# what the two lists name. lavacli comes as source: it is built with the setuptools of requirements-build.txt, installed first;
# --no-build-isolation keeps pip from fetching an unpinned build tool from the network. setuptools and pip are removed
# afterwards: the running agent installs nothing, and what is not there needs no security updates.
COPY docker/lava/requirements-build.txt docker/lava/requirements.txt /tmp/
RUN python3 -m venv /opt/lava \
 && /opt/lava/bin/pip install --no-cache-dir --no-compile --require-hashes --no-deps -r /tmp/requirements-build.txt \
 && /opt/lava/bin/pip install --no-cache-dir --no-compile --require-hashes --no-deps --no-build-isolation -r /tmp/requirements.txt \
 && /opt/lava/bin/pip uninstall -y setuptools pip \
 && rm /tmp/requirements-build.txt /tmp/requirements.txt

# releng-scripts turns an image's file addresses into a LAVA job; fetched by BuildKit at exactly this commit (no git needed here).
# The agent and its list of images: changing boards.toml therefore means a new image.
ADD ${RELENG_REPO}#${RELENG_COMMIT} /opt/releng-scripts
# The folder comes first, with its own mode: a folder that "COPY --chmod=0644" creates gets that mode too, and without the
# execute bit uid 1001 cannot open anything in it ("Permission denied" at the start of the agent).
RUN install -d -m 0755 /opt/agl-lava
COPY --chmod=0644 lava/agent.py lava/boards.toml /opt/agl-lava/

# 1001 is the owner of the result folders that nightly-collect.sh creates: the only place the agent writes.
# The two variables tell the agent where the image keeps the tools; the run's own settings come from kit/lava/run.sh.
USER 1001:1001
ENV AGL_LAVA_LAVACLI=/opt/lava/bin/lavacli AGL_LAVA_RELENG=/opt/releng-scripts
ENTRYPOINT ["/opt/lava/bin/python", "/opt/agl-lava/agent.py"]
