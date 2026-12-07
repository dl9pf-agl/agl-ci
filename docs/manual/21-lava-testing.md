# 21 LAVA testing of nightly images

*Read this if you want to know how a nightly image is tested on a LAVA lab, set that up, or find out why a test did not run.*

Status (2026-12-02): **implemented**: the agent, its tests, the container image and its start script. One job has run against the
real lab, from a developer machine (job 37345, `pass`). **The agents do not run on a build host yet.** One image is listed: `meta-agl`, `qemux86-64`, `agl-image-minimal`, boot and `dumpjournal`.

## 1 How it works
```
build host                                                  download server           LAVA lab
nightly-collect.sh  <date>/<repo>/<machine>/<target>/  ---> pulled every minute  <--- the job downloads kernel
                    lava-report/   (empty, inside)                                    and root file system
lava agent  (1) server serves the same SHA256SUMS; kernel and rootfs download and match
            (2) releng-scripts create-jobs.py -> lavacli jobs validate -> jobs submit (once)  -----> job
            (3) lavacli jobs show, until Finished; then results, jobs logs             <----------- results
            (4) <target>/lava-report/: job.yaml, job.id, lava.log, result.toml ---> pulled like any new file
```
- The agent runs on the trusted build host in its own containers, several side by side. Each image is handled by the one that
  holds the lock of its result folder. **No GitHub job runs in these containers**, so no workflow can reach the lab token.
- It has no queue and no database: the files in the result folder are its state. It looks at every unfinished image once per
  round (default every 60 s), so a restart goes on where it stopped.
- A LAVA result never fails a build. **Only nightly images are tested.** Pull request images are not (they are not published,
  see "8 Not done").

## 1a The call graph, from the build to the test
Read it top to bottom. The right column says where a step runs.

```
meta-agl  ci.yml      cron 17:17 UTC (GitHub starts it hours late), or started by hand        GitHub
  | uses  agl-ci  layer-ci.yml  at the commit that ci.yml pins
  v
layer-ci.yml
  matrix        verify-release.sh checks the signature of the builder image (ci/builder.digest);      GitHub runner
  |             _matrix.py lists the images of the tier
  +--> check-layer     check-layer.sh                                                                 build host
  +--> build, one job per image                                                                       build host, pool agl-pr
  |      checkout.sh > fetch.sh > validate.sh > build.sh (kas in the builder image)                   a runner container
  |      > vulnscout-scan.sh > collect.sh                                                              with a Sysbox sidecar
  |            collect.sh runs, as root in the builder image:  nightly-collect.sh
  |            it writes  <cache>/nightly/<date>/<repo>/<machine>/<target>/
  |                           the image files, the kernel, build.toml, resolved-pins.yml, report-*/, <target>.SHA256SUMS
  |                       <target>/lava-report/     EMPTY, owner uid 1001: "test this image"
  +--> nightly-finalize     writes <date>/COMPLETE once every build of the run is done
  |
  |  every minute, the download server pulls over rsync (read-only, private network)
  |     builder:  kit/mirror/rsyncd.sh   (container agl-rsyncd, the folder nightly/)
  v     download server:  cron > kit/release/run.sh nightly > kit/mirror/pull-sync.sh > latest-nightly.sh
download server  http://<download server>/nightly/<date>/<repo>/<machine>/<target>/   (nginx, autoindex)
  |            the link nightly/latest points at the newest run that has an image
  |
  |  the same files are read by two parties over HTTP:
  |     the agent (the SHA256SUMS file only)           the LAVA lab (kernel and root file system)
  v                                                                          ^
agent containers  agl-lava1, agl-lava2   started by kit/lava/run.sh, image lava@digest     build host, pool agl-pr
  |   settings: /etc/agl-lava/agent.env (address)   /etc/agl-lava/lab.toml (url, user, token)
  v
  lava/agent.py   one round every 60 s, for each image of boards.toml that has <target>/lava-report/ and no result.toml
     1 arrive   the download server serves the same SHA256SUMS as the local folder; kernel and root file system are
     |          downloaded from it and match their sums                             (waits up to arrive_minutes)
     2 submit   releng-scripts utils/create-jobs.py (options: releng_args of the image) > job.yaml > lavacli jobs validate
     |          > lavacli jobs submit
     |          submit.started is written first, job.id after: the submit is never repeated
     3 follow   lavacli jobs show until Finished (up to job_minutes) ----------------------> LAVA lab runs the job:
     |          then the test results and lavacli jobs logs  <----------------------------   boots the image, tests
     4 write    lava-report/lava.log, then result.toml (written whole, token filtered)
  |
  |  the next pull of the download server copies the new files (never agent.lock)
  v
download server  .../<target>/lava-report/{job.yaml, job.id, lava.log, result.toml}
```

What happens when a step fails is in the docstring of `lava/agent.py` and in "6 When nothing happens". In short: a step that
raises is tried again every round until the time of its stage is over (`arrive_minutes`, `job_minutes`); then it becomes a
result (`not-arrived`, `incomplete` or `error`). The only exception is the submit: it is never repeated.

**What starts a test.** An agent tests an image when all of these hold: the image has an entry in `boards.toml`; its folder has
`lava-report/` without `result.toml` (nightlies built before 2026-12-02 have none and are never tested); the sums file is there;
no other agent holds the lock. Nothing else triggers it: no webhook, no queue, no call from the build.

**What runs today (2026-12-02).** The build to download-server part runs with every nightly. The `lava-report/` folder is made
by nightlies of callers that pin `agl-ci` `4d1909b` or later. The agent container has not been started on a host. The path from
the agent code to the lab was proved from a developer machine with `lava/agent.py`, releng-scripts and `lavacli` (job 37345).

## 2 The files of a result folder
| File | Written | Meaning |
|---|---|---|
| `agent.lock` | first look | held while one agent works on the image; never copied to the server (`*.lock`) |
| `job.yaml` | before validate | the job as submitted |
| `submit.started` | just before submit | a submit was tried: it is **never repeated** |
| `job.id` | after submit | the LAVA job number; its age is the job's age |
| `lava.log` | job finished | `lavacli jobs logs`, filtered |
| `result.toml` | at the end | the report; with it the image is done |

```toml
outcome = "fail"
message = ""
job = "1234"
job_url = "https://<lab>/scheduler/job/1234"
failed = ["1_dumpjournal.<case>"]
```

| `outcome` | Meaning |
|---|---|
| `pass` | LAVA health `Complete`, no test case failed (`lava.read-feedback` is ignored) |
| `fail` | health `Complete`, the cases in `failed` failed |
| `incomplete` | LAVA did not complete the job (health in `message`) |
| `not-arrived` | the files were not complete on the download server within `arrive_minutes` |
| `error` | anything else; `message` says what. Look in LAVA before doing it again |

To test an image **again**, remove `result.toml`, `submit.started` and `job.id` of its folder on the build host. The download
server never replaces a file it has (`--ignore-existing`), so the new result does not reach it: remove the old files there too.

## 3 The images: `lava/boards.toml`
| Key | Meaning |
|---|---|
| `repo`, `machine`, `target` | the image folder in a nightly |
| `releng_machine` | the machine template of releng-scripts |
| `kernel`, `rootfs` | file names in the image folder; both must be listed in its sums file |
| `tests` | releng test names; the boot is always part of the job |
| `releng_args` | optional: further options for `create-jobs.py` of this image, a list of strings, for example `["--boot", "ramdisk"]`. Images differ here (how they boot, tags of the device, extra files); look at `create-jobs.py --help` of the pinned releng-scripts. The agent refuses the options it sets itself (`--machine`, `--url`, `--kernel-img`, `--rootfs-img`, `--name`, `--test`, `--output`, also abbreviated), so that no key of this table is overridden. Files that an option names (such as `--dtb-img`) are **not** checked for arrival; they must be listed in the sums file and served like the kernel |
| `gate_nightly`, `gate_pr` | optional, default `report`: may a failed result turn the nightly run, or the pull request run, red; see 5c |
| `arrive_minutes` | how long to wait for the files on the download server (from the collect step) |
| `job_minutes` | how long a submitted job may take, queue included, before it is cancelled |

An image without an entry is not tested; its `lava-report/` folder stays empty. To add one: the machine needs a releng template and,
for a board that boots over the network, its netboot files in the nightly (not collected today).

## 4 The token
- `lab.toml` on the build host, in a root-only folder, readable by the agent's user only, never in git:
  ```toml
  url = "https://<lab>/RPC2"
  username = "<user>"
  token = "<token>"
  ```
- **lavacli 3.2.0 prints the token** when the server answers 401 or 404 at the connect (`... for url:
  http://user:TOKEN@host/RPC2`; seen on 2026-11-27 with a local fake server). The agent captures every byte lavacli prints and
  replaces the token before it looks at it; everything it logs or writes is filtered again.
- lavacli puts the token **unencoded** into the URL. A token with `/` or `@` breaks the URL apart and the error message shows a
  **piece** of it, which no filter finds (seen with the real tool). The agent refuses anything but 8 or more letters, digits
  and `. _ ~ -`.
- The token is written only into lavacli's configuration in a private folder (a tmpfs in the container), never given as an
  argument. Do not run `lavacli identities show` or `tokens show` in a log, and do not use `identities add --token` under `set -x`.
- Use a LAVA user that may only submit; rotate the token on any doubt.
- **Who else can read it:** root on the build host. A build job can too while the sidecar is privileged; with the Sysbox sidecar
  (chapter 05) it cannot read the host disk, if the acceptance checks pass on that host. Build jobs write the nightly area, so
  they can also put a false result there.

## 5 Settings and running it by hand
| Option | Environment | Default | Meaning |
|---|---|---|---|
| `--nightly` | `AGL_LAVA_NIGHTLY` | required | nightly area of the builder's cache |
| `--artifact-url` | `AGL_LAVA_ARTIFACT_URL` | required | the download server as the lab reaches it (a host setting, not committed) |
| `--lab` | `AGL_LAVA_LAB` | `/etc/agl-lava/lab.toml` | the lab file |
| `--releng` | `AGL_LAVA_RELENG` | `/opt/releng-scripts` | checkout of releng-scripts |
| `--boards` | `AGL_LAVA_BOARDS` | `lava/boards.toml` | the images |
| `--lavacli` | `AGL_LAVA_LAVACLI` | `lavacli` | the tool |
| `--config-home` | `AGL_LAVA_CONFIG_HOME` | `/tmp/agl-lava` | private folder for lavacli's configuration |
| `--interval` | | 60 | seconds between rounds |
| `--once` | | | one round, then end |

`create-jobs.py` of releng-scripts runs with the same Python as the agent and needs `jinja2`. The agent needs Python 3.11 or
newer.

## 5a The container image
`ghcr.io/<owner>/<repo>/lava`, built, compared, scanned, signed and verified by the `images` workflow like the other images
(chapter 03). Content: Debian slim, `lavacli` and `jinja2` from `docker/lava/requirements.txt`, releng-scripts at
`RELENG_COMMIT` of `docker/pins.env` (our copy of the AGL repository) and `lava/agent.py` with `boards.toml`. It runs as uid
1001, the owner of the result folders. No build tools, no GitHub runner and no Docker client: the container holds the lab token.
A change of the agent or of `boards.toml` is a new image. The package can be pulled without a login (checked 2026-11-30).

## 5b Starting the agents on a build host
```
sudo install -d -m 0700 /etc/agl-lava
sudo install -m 0400 -o 1001 -g 1001 lab.toml /etc/agl-lava/lab.toml     # then remove your copy
sudo install -m 0600 kit/lava/agent.env.example /etc/agl-lava/agent.env   # then edit LAVA_ARTIFACT_URL in it
sudo kit/lava/run.sh                                                      # kit/lava/run.sh stop removes them
```
The download server address is a setting of the host: it is read from `/etc/agl-lava/agent.env` (owner root, not writable by
others, else `run.sh` refuses) or from the environment variable of the same name, which wins. It is never committed.
`run.sh` starts `LAVA_SLOTS` containers (`agl-lava1`, ...; default 2) without privileges, with a read-only root file system and
only two mounts: the nightly area and the lab file. It refuses an untrusted host and a host with privileged sidecars. The image
is the one pinned in `kit/lava/image.digest`, verified with cosign; a new image needs a new pin and a new run. A change of the
settings is a new run. The host scripts do not manage the agents yet.

## 5c Raising the bar: a LAVA result can turn a run red
Prepared, **switched off**; until it is switched on, a LAVA result never fails a build. The two kinds of run have a switch each,
so that one can be turned on without the other:
- **nightly runs:** the caller repository sets the variable `AGL_LAVA_RESULTS_URL` to the download server (public: it appears in
  the run log) and the image has `gate_nightly` other than `report` in `lava/boards.toml`; then the caller pins that `agl-ci`
  commit. `layer-ci.yml` runs the job `lava-gate` after a nightly whose builds all passed.
- **pull request runs:** `gate_pr` of the image. It has no effect yet: LAVA does not run for pull requests (see "8 Not done").

| level | Red when | Only a warning |
|---|---|---|
| `report` (default) | never; the result is not waited for | |
| `tests` | `fail`, `incomplete` | `not-arrived`, `error`, no result in time |
| `strict` | anything but `pass`, also no result in time | |

Suggested order: weeks of `report`, then `tests`, then `strict` once the lab and the pull are proven. The job reads the
published `<target>/lava-report/result.toml` and needs no token. It waits up to `arrive_minutes` + `job_minutes`, at most 350
minutes, and holds the nightly's concurrency group that long. A wrong level in either key stops it with exit status 2.

**Trust:** the result files are written on the build host, where build jobs can write too. The gate catches broken images; it
is no proof against a build that fakes its own result. Do not gate untrusted builds on it.

## 6 When nothing happens
| Seen | Likely cause |
|---|---|
| no `lava-report/` folder | the nightly was built by an engine without this change, or the collect step failed |
| `lava-report/` stays empty | no entry in `boards.toml`; no agent running; the sums file is missing |
| log line `... trying again` | the stage is still within its time; the line names the reason |
| `not-arrived` | the download server's pull is not working, or `--artifact-url` is wrong |
| `error`, `create-jobs.py` | template or releng checkout problem |
| `error`, `a submit was started and no job number saved` | the agent stopped during the submit: look in LAVA |
| the agent ends at start with `the token must be ...` | the token has characters that cannot be filtered |

## 7 Tests
`python3 lava/agent_test.py` (part of `scripts/lint.sh`): a fake nightly area, a local web server, a fake lavacli and a fake
generator; arrival check, single submit, every outcome, locks, and that the token is never shown. `kit/lava/run_test.sh` checks
the start script with stub commands: a good host, every refusal, and that the lab file is never read. With
`LAVACLI_REAL=<path to lavacli>` one more test runs the real tool against a local server that refuses the login.

## 7a Reading the code
`lava/agent.py` is one file without dependencies beyond Python. Its docstring describes the files, the flow and the failure
rules; every class, function and test says what it does and why. Top to bottom:

| Part | Job |
|---|---|
| `main` | options, then one `Agent.round` per interval |
| `Agent.round` | find unfinished images, take the lock of one |
| `Agent.advance` | choose the step from the files that exist; turn a late failure into a result |
| `Agent.submit`, `Agent.arrived` | steps 1 and 2: the files on the server, the job, the single submit |
| `Agent.follow` | steps 3 and 4: wait, log, verdict |
| `Agent.result`, `Agent.write` | `result.toml` and the other files: filtered, never half written |
| `Lab` | every call of `lavacli`, and the token filter |

## 8 Not done
- A step of the host scripts for the agents (today: `kit/lava/run.sh` by hand, see 5b).
- Agents running on a build host, and the first nightly tested by them.
- **TODO: extend LAVA to pull request runs.** Today a pull request (tier `push-pr`) builds and publishes nothing: the image
  stays on the runner. Two things are missing:
  1. **Pull request runs must upload their images to the staging area** of the build host, a place the agents and the download
     server can read, with a folder per pull request and commit. That needs its own folder layout, a clean-up, and a decision
     for pull requests of forks: their images must not reach the lab that holds the token, so only pull requests of the
     repository itself (pool `agl-pr`) qualify.
  2. **A LAVA run must report its result to the GitHub pull request**, as a check or a comment. The agent must not hold a
     GitHub token (no workflow code and no token in its container), so the report has to come from a job of the workflow that
     waits for `result.toml` on the download server and posts it with the token of its own run. The nightly runs need no
     such report: their result is the file.
- The first job from a build host to the real lab, and the arrival of its folder on the download server.
