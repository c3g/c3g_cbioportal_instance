# c3g_cbioportal_instance
_Last Modified:_ 2026-12-14

**Authors:** Gerardo Zapata

> ⚠️ AI-slop. This README and the code in this repo (entrypoint.sh, reports_server.py, Containerfile, run.sh, deploy/, the OPA policy) were written with an AI assistant (Claude, Anthropic).

<br/>

---

<br/>

## How it works

![overview of c3g_cbioportal_instance](overview.png)

<sub>Diagram source: [`overview.svg`](overview.svg).</sub>

One VM, one image, two podman pods: the **builder pod** imports and never serves, and the **host pod** serves and never imports.

1. **Data in.** Each cohort (one cBioPortal study plus its reports) arrives in `~/cbioportal/inbound/<cohort>/`.
2. **Check + build.** Each cohort is compared with the live snapshot (`CURRENT`). Only new or changed cohorts are imported, into a new snapshot.
3. **Promote.** Shows what changes, asks, then points `CURRENT` at the new snapshot.
4. **Sync.** At 06:00 and 18:00 (or on `sync-now`), the host copies `CURRENT` and switches to it without a restart.
5. **OPA.** Decides which COmanage group sees which study, from `~/cbioportal/opa/data.json`.
6. **User.** Reaches the portal over HTTPS (`https://cbioportal.c3g-app.sd4h.ca`).
7. **Login.** Goes through COmanage / CILogon. The token carries the person's groups, and they see a study only when one of their groups is listed for it.

**Layout on the VM** (these paths are the scripts' defaults, so the commands below need no extra settings):

```
~/c3g_cbioportal_instance/        this repo; run every command from here
~/cbioportal/
├── inbound/<cohort>/             one cBioPortal study (meta_study.txt, data_*.txt, ...)
│   └── reports/                  its PCGR / ORANGE / IF staining / Djerba reports
├── snapshots/<id>/  CURRENT      built databases; CURRENT = the one to serve
└── opa/authz.rego  data.json     who sees which study (copied from c3g-opa-policies)
~/cbioportal-build/               build scratch (local disk)
~/cbioportal-volume/              the host pod's /data
```

<br/>

---

<br/>

## Building

**Where each step runs:**
- **Start** and **1–4**: on the VM, as the service user, in `~/c3g_cbioportal_instance`.
- **0**: on the HPC (Narval / Cardinal), where the pipeline output is.

**First time:** Start → 0 → 1 → 2, then [Hosting](#hosting), then 4. **Every new cohort after that:** 0 → 1 → 2 → 3 → 4.

### Start: on the empty VM (once)

Clone this repo, pull the image (private: `podman login` first) and create the folders.

```bash
git clone https://github.com/c3g/c3g_cbioportal_instance.git ~/c3g_cbioportal_instance
podman login ghcr.io                    # classic token with read:packages, authorized for the c3g org
podman pull ghcr.io/c3g/c3g_cbioportal_instance:latest
mkdir -p ~/cbioportal/{inbound,snapshots,opa} ~/cbioportal-build ~/cbioportal-volume
```

### 0. On the HPC (Narval / Cardinal): send the cohort to the VM

Run this **on the HPC (Narval / Cardinal)**, from a clone of this repo there. `add.sh` collects the study folder and the reports, shows what it will do, asks, then sends everything to the VM in **one transfer**.

- The VM's `~/cbioportal/inbound/` must exist already (Start).
- ssh from the HPC to the VM must work (your key in the VM's `~/.ssh/authorized_keys`).

```bash
# on Narval / Cardinal, e.g. in your home: clone once
git clone https://github.com/c3g/c3g_cbioportal_instance.git ~/c3g_cbioportal_instance
cd ~/c3g_cbioportal_instance
SHARED=almalinux@<VM>:cbioportal ./deploy/c3g-cbioportal-add.sh \
  /path/to/your/cohort/cbioportal_study/ \
  /path/to/your/cohort/report/
```

- The first folder is the pipeline's cBioPortal study folder (`meta_study.txt` inside). Its name becomes the cohort folder's name on the VM (`cohort-X` below).
- After it, give one or more report folders (e.g. the oncoanalyser, PCGR and Djerba output folders). They are searched recursively, so give them as the pipeline wrote them.
- A report named after the tumour DNA (`<P>-DT<suffix>`, as the MoH oncoanalyser and Djerba runs name them) is copied as `<P>-T<n><suffix>`, after the `<P>-T<n>/` group folder it sits in. Each tumour of a patient has its own group (= its SAMPLE_ID), so `<P>-T0/` and `<P>-T1/` reports stay apart.
- A report found more than once with the same content (e.g. Djerba's copy in oncoanalyser's `results/`) is copied once. Two different reports with the same name make `add.sh` stop.

On the VM, the cohort ends up as one folder:

```
~/cbioportal/inbound/cohort-X/
├── meta_study.txt, data_*.txt, case_lists/ ...
└── reports/<SAMPLE_ID>.orange.pdf ...
```

Name each report `<SAMPLE_ID or PATIENT_ID><suffix>`. A `-T` on the ID may be present or missing, so `S1-T.orange.pdf` still goes to sample `S1`. Each type is optional.

| Report | Suffix | Tab in the patient view |
|---|---|---|
| PCGR | `.pcgr_acmg.grch38.flexdb.html` | PCGR report |
| ORANGE | `.orange.pdf` | ORANGE report |
| IF staining | `.if_staining.pdf` | IF staining |
| Djerba | `_report.research.pdf` | Djerba report |

- Snapshots **hard-link** the reports in `inbound/`, so each file is stored once. To update a report, use `add.sh` or `rsync`, which write a new file. **Never `cp` over an existing report**: that would change the file a live snapshot points to.
- **Update a cohort:** run `add.sh` again. **Remove a cohort:** on the VM, `rm -r ~/cbioportal/inbound/cohort-X`. Then go to step 1.
- Start step 1 only after the transfer has finished.

### 1. Back on the VM: check + build

Shows `NEW` / `CHANGED` / `SAME` / `REMOVED` and each cohort's report counts, then asks before building. A build can take hours, so run it in `tmux`.

```bash
cd ~/c3g_cbioportal_instance
tmux new -s cbio-build
./deploy/c3g-cbioportal-check.sh
#   status   action   study_id   samples  detail
#   NEW      import   cohort_x   20       folder cohort_x, 14 file(s), 40 report(s)
#                                         reports: PCGR 20/20, ORANGE 20/20
# Build snapshot <id> as planned above? [y/N]
# -> Snapshot ready: ~/cbioportal/snapshots/<id>
```

### 2. Promote

Shows what changes against `CURRENT`, asks, then writes `CURRENT`.

```bash
./deploy/c3g-cbioportal-promote.sh <id>
```

### 3. Go live

The first time, the host isn't running yet: go to [Hosting](#hosting) instead. After that, the host switches at 06:00 and 18:00. To switch now:

```bash
podman exec c3g-cbioportal /app/entrypoint.sh sync-now
```

To roll back, promote the previous id.

### 4. Give access

A new study is **hidden from everyone** until it is listed in `data.json` in c3g-opa-policies and copied to the VM ([Who can see what](#who-can-see-what)).

### Incremental builds

Each cohort gets a fingerprint: the sha256 of every file in its folder and in `reports/`. The check compares it with `CURRENT`:

| Status | Meaning | The build |
|---|---|---|
| `NEW` | not in `CURRENT` | imports it |
| `CHANGED` | any file added, changed or removed | re-imports the **whole** cohort |
| `SAME` | same fingerprint | keeps it from `CURRENT` |
| `REMOVED` | folder gone from `inbound/` | removes it (asks for a typed `yes`) |

A **full** build (empty database, every cohort) runs:
- the first time;
- after an image upgrade;
- after a change to `config/report_types.tsv` or the report URL;
- with `FULL=true`.

The time for one cohort is ~1 min per sample.

<br/>

---

<br/>

## Hosting

On the VM, after Building Start (repo, image and folders are there).

### 1. Secrets

```bash
printf '%s' '<oidc_client_secret>' | podman secret create C3G_CBIOPORTAL_OIDC_CLIENT_SECRET -
python3 -c 'import secrets; print(secrets.token_hex(16), end="")' | podman secret create C3G_CBIOPORTAL_CH_PASSWORD -
```

### 2. OPA files (from c3g-opa-policies)

Clone c3g-opa-policies (private: needs access to the repo), then copy its two cBioPortal files to `~/cbioportal/opa/` ([Who can see what](#who-can-see-what)).

```bash
git clone https://github.com/c3g/c3g-opa-policies.git ~/c3g-opa-policies
cp ~/c3g-opa-policies/c3g_cbioportal/authz.rego ~/c3g-opa-policies/c3g_cbioportal/data.json ~/cbioportal/opa/
```

### 3. Units

The three unit files come from this repo (cloned in Building Start). Copy them, then fill in `<issuer_url>` and `<client_id>` in the portal unit.

```bash
cd ~/c3g_cbioportal_instance
mkdir -p ~/.config/systemd/user
cp deploy/c3g-cbioportal-pod.service deploy/c3g-cbioportal-opa.service deploy/c3g-cbioportal.service ~/.config/systemd/user/
nano ~/.config/systemd/user/c3g-cbioportal.service
```

### 4. Start

`~/cbioportal/snapshots/CURRENT` must exist first ([Building](#building), Start and steps 0–2).

```bash
systemctl --user daemon-reload
systemctl --user enable c3g-cbioportal-opa.service c3g-cbioportal.service
systemctl --user enable --now c3g-cbioportal-pod.service    # pod -> OPA -> portal
podman logs -f c3g-cbioportal                               # ready at "All services up, serving snapshot <id>"
```

### 5. Stop / restart

```bash
systemctl --user stop c3g-cbioportal-pod.service            # whole host pod, ClickHouse stops last (up to 5 min)
systemctl --user start c3g-cbioportal-pod.service
```

<br/>

---

<br/>

## Who can see what

Two files in `~/cbioportal/opa/`, read by the OPA container. Both are copies from **c3g-opa-policies** (`c3g_cbioportal/`, [Hosting](#hosting) step 2). Make access changes there, not on the VM.

| File | What |
|---|---|
| `authz.rego` | The rule: a study is visible to its listed groups and to the admin groups |
| `data.json` | Which COmanage group sees which study |

```json
{
  "admin_groups": ["c3g-cbioportal-admins"],
  "study_groups": {
    "<cancer_study_identifier>": ["<COmanage group>", "..."]
  }
}
```

`<cancer_study_identifier>` is the study id from the cohort's `meta_study.txt`. The check output (`study_id` column) and `entrypoint.sh studies` show it too.

```bash
grep cancer_study_identifier ~/cbioportal/inbound/cohort-X/meta_study.txt
#   cancer_study_identifier: cohort_x
```

**After a change in c3g-opa-policies**, on the VM: pull, copy, apply. OPA reloads the files by itself, and `sync-access` applies them now instead of at 06:00 / 18:00.

```bash
git -C ~/c3g-opa-policies pull
cp ~/c3g-opa-policies/c3g_cbioportal/authz.rego ~/c3g-opa-policies/c3g_cbioportal/data.json ~/cbioportal/opa/
podman exec c3g-cbioportal /app/entrypoint.sh sync-access
```

| To... | Do |
|---|---|
| Let a person see a study | Add them to one of the study's COmanage groups (applies at their next login) |
| Let a group see a study | Add the group to the study's line in `data.json` (c3g-opa-policies), then pull, copy, `sync-access` |
| Hide a study from a group | Remove the group from the study's line, then pull, copy, `sync-access` |
| Give C3G staff every study | Put their group in `admin_groups` |

- **Fail closed.** A study missing from `data.json` is hidden from everyone. If OPA is down, every study is hidden.
- Group names must match the token's `groups` claim exactly.
- Coming next: OPA reads c3g-opa-policies directly (bundle), with no pull/copy step.

<br/>

---

<br/>

## Resources

### Projection: 1,000 samples in ~50 cohorts, a build every ~5 new samples

Extrapolated from builds on SD4H Cardinal (~20 samples per cohort). Not measured.

| | Projection |
|---|---|
| Builds over the project | 1,000 / 5 ≈ **200** |
| Full build at 1,000 samples | ~1 min per sample → **~16–17 h** |
| Incremental build (5 samples added to one ~20-sample cohort) | that cohort re-imported whole → **~20–25 min** |
| Builder memory | ~2–3 GB real per ~20-sample cohort (cohorts import one after the other) |
| Builder CPU | ~1 core (single-threaded import), 2.5 at most |
| Snapshot database at 1,000 samples | ~1.5–2 GB (~1.6 MB per sample) |
| ORANGE reports at 1,000 samples | ~8.4 GB, stored once: snapshots hard-link the files in `inbound/` |
| Snapshots if never deleted | ≈ **150–200 GB** over 200 builds, plus the same again in build scratch |
| Host `/data` | 2 × one snapshot + MongoDB + logs ≈ 6 GB |

- A full build (first build, image upgrade, `FULL=true`) takes the whole ~16–17 h, so plan image upgrades for a quiet period. The portal is not slowed down: the builder is capped at ~90% of the VM's cores and yields to the portal (low CPU weight).
- Keep `CURRENT` plus ~2 older snapshots for rollback, and delete each `~/cbioportal-build/build_<id>/` after a good build. Never deleting them would not fit a ~100 GB data disk.

### Image and repo

| What | Size |
|---|---|
| Image `ghcr.io/c3g/c3g_cbioportal_instance` | 2.1 GB (amd64 `.tar`) |
| Repo | ~1 MB of files, ~40 MB with git history |

<br/>

---

<br/>

## Commands

**Where:** `add.sh` runs on the HPC (Narval / Cardinal). Every other command runs on the VM as the service user, from `~/c3g_cbioportal_instance`. Settings are passed as environment variables in front of the command, e.g. `FULL=true ./deploy/c3g-cbioportal-check.sh`.

### `deploy/c3g-cbioportal-add.sh`

Copies one cohort into `inbound/<folder>/` in one rsync. That includes the study folder and every report found under the report folders, which land in `reports/` (flat). The cohort folder becomes an exact mirror: files not given are deleted there. Other cohorts are not touched.

```
[SHARED=...] ./deploy/c3g-cbioportal-add.sh [--yes] <study_folder> [<report_folder> ...]
```

| Flag / variable | Default | Meaning |
|---|---|---|
| `<study_folder>` | | The pipeline's cBioPortal study folder (`meta_study.txt` inside) |
| `<report_folder>` | | Searched recursively for report files. If none are given and the study has no `reports/`, the VM's `reports/` is left as it is. Same name found twice: identical = one file, different = stop |
| `--yes` | | No confirmation question |
| `SHARED` | `~/cbioportal` | The drop folder: a local path, or `user@VM:cbioportal` (over ssh) |
| `CHECK` | `false` | `true` = run the check right after (local `SHARED` only) |
| `GROUP_TAG` | `-DT` | A report named `<P><GROUP_TAG><suffix>` under a `<P>-T<n>/` folder is copied as `<P>-T<n><suffix>`. Empty = no renaming |
| `REPORT_TYPES` | `config/report_types.tsv` | The report types to look for |

### `deploy/c3g-cbioportal-check.sh`

Compares every cohort in `inbound/` with `CURRENT`, prints the plan, asks, then runs `c3g-cbioportal-build.sh`. If nothing changed, nothing is built. The plan is saved to `~/cbioportal-build/plans/<id>.json`.

```
[FULL=true] [PROMOTE=true] ./deploy/c3g-cbioportal-check.sh [--yes]
```

| Flag / variable | Default | Meaning |
|---|---|---|
| `--yes` | | No question. Refused when cohorts would be removed, unless `CBIO_ALLOW_REMOVE=true` |
| `FULL` | `false` | `true` = full rebuild (empty database, every cohort) |
| `PROMOTE` | `false` | `true` = promote right after a good build (still asks) |
| `OPA_URL` | (empty) | `http://169.254.1.2:8181` = warn about studies OPA does not list |
| `CBIO_ALLOW_REMOVE` | `false` | Allow removals with `--yes` |
| `SHARED` | `~/cbioportal` | The drop folder (`inbound/`, `snapshots/`) |
| `SCRATCH_ROOT` | `~/cbioportal-build` | Plans and build scratch (local disk) |
| `IMAGE` | `ghcr.io/c3g/c3g_cbioportal_instance:latest` | Same tag as the host pod |
| `SNAPSHOT_ID` | `YYYYmmdd-HHMMSS` (now) | Id of the new snapshot |
| `CBIO_REPORTS_URL` | `https://cbioportal.c3g-app.sd4h.ca/reports` | Report URL written into the snapshot |
| `BUILD_CPUS` | `3` | The builder's CPU cap: ~90% of the VM's cores, rounded down (`nproc` 4 → 3, 8 → 7) |
| `BUILD_CPUSET` | (empty) | Optional: also pin the builder to these cores (e.g. `6-7`). Needs the `cpuset` controller delegated |
| `SHARED_LABEL` | `z` | SELinux label of the drop folder. Empty on NFS |

### `deploy/c3g-cbioportal-build.sh`

Builds one plan in the capped builder pod: a CPU cap, a hard memory cap, killed first if the VM runs short. Usually started by the check. Run it directly to build a plan you declined earlier, which is re-verified first. Only one build runs at a time. The result is `~/cbioportal/snapshots/<id>/`, with `READY` written last.

```
./deploy/c3g-cbioportal-build.sh ~/cbioportal-build/plans/<id>.json
```

| Variable | Default | Meaning |
|---|---|---|
| `PROMOTE` | `false` | `true` = promote after a good build |
| `OPA_URL` | (empty) | Warn about studies OPA does not list |
| `MEMORY` | `10g` | Hard memory cap, no swap. Exit 137 = killed by it |
| `BUILD_CPUS` | `3` | CPU cap: ~90% of the VM's cores, rounded down (empty = no cap, laptop only) |
| `BUILD_CPUSET` | (empty) | Optional own cores; needs the `cpuset` controller delegated |
| `BUILD_CPU_SHARES` | `128` | CPU weight (the host has 1024) |
| `BUILD_OOM_SCORE_ADJ` | `800` | Killed first if the VM runs out of memory |
| `BUILD_IO_WEIGHT` | (empty) | Optional disk I/O weight (10–1000) |
| `CBIO_IMPORT_JAVA_OPTS` | `-Xms1G -Xmx4G` | Importer JVM memory |
| `CH_MAX_MEMORY` | `4294967296` | ClickHouse memory (bytes) |
| `CHECK_CGROUPS` | `true` | `false` = skip the cgroup check (laptop only) |
| `SHARED`, `SCRATCH_ROOT`, `IMAGE`, `CBIO_REPORTS_URL`, `SHARED_LABEL` | as in the check | |

### `deploy/c3g-cbioportal-promote.sh`

Checks a snapshot (`READY`, same cBioPortal version) and shows the studies that are `ADDED`, `REMOVED`, `rebuilt` or `same`, with their reports. It then asks and writes `CURRENT`, logging each change in `snapshots/promote.log`. A study that would disappear needs a typed `yes`. To roll back, promote the previous id.

```
./deploy/c3g-cbioportal-promote.sh <id> [--yes]
```

| Flag / variable | Default | Meaning |
|---|---|---|
| `<id>` | | Snapshot id (`ls ~/cbioportal/snapshots`) |
| `--yes` | | No question. Refused when a study would be removed, unless `CBIO_ALLOW_REMOVE=true` |
| `SHARED`, `IMAGE`, `BUILD_CPUS`, `BUILD_CPUSET`, `SHARED_LABEL`, `CBIO_ALLOW_REMOVE` | as in the check | |

### `podman exec c3g-cbioportal /app/entrypoint.sh <command>`

Commands run inside the running portal. None of them needs a restart.

| Command | What it does |
|---|---|
| `sync-now` | Switch to `CURRENT` now (if it changed), re-apply OPA's groups and clear the cache, instead of waiting for 06:00 / 18:00 |
| `sync-access` | Ask OPA now, print each study whose groups change (`old -> new`) and apply them. Run it after every `data.json` change |
| `studies` | List studies and their groups (`C3G_OPA_DENY` = hidden) |
| `snapshots` | List `CURRENT`, the snapshot being served, the last and next sync, and every snapshot (`*` = served, `>` = `CURRENT`) |

Logs: `podman logs -f c3g-cbioportal`. In the volume: `/data/logs/sync.log` (every sync) and `/data/logs/snapshot_switch.log` (every switch).

### Health and OPA checks

| Command | What it does |
|---|---|
| `podman healthcheck run c3g-cbioportal` | `healthy` when ClickHouse, MongoDB, session-service, the webapp and the report server all answer |
| `curl -s -X POST http://127.0.0.1:8181/v1/data/c3g_cbioportal/authz/study_access` | Show what OPA allows now: study → groups |
| `podman ps --pod` | `c3g-cbioportal-opa` and `c3g-cbioportal` in pod `c3g-cbioportal`, plus the builder pod while a build runs |

### `systemctl --user ... <unit>`

| Unit | What it is |
|---|---|
| `c3g-cbioportal-pod.service` | The host pod: network and ports `8080` (portal), `8090` (reports), `127.0.0.1:8181` (OPA). Starting it starts OPA, then the portal |
| `c3g-cbioportal-opa.service` | OPA, reading `~/cbioportal/opa/` |
| `c3g-cbioportal.service` | The portal. Settings in the unit: `<issuer_url>`, `<client_id>`, `CBIO_SYNC_TIMES` (`06:00 18:00`), `TZ`, `CBIO_DB_SNAPSHOT` (`current`, or an id to pin) |

| Action | Command |
|---|---|
| Start / stop / restart everything | `systemctl --user start\|stop\|restart c3g-cbioportal-pod.service` |
| Restart the portal only | `systemctl --user restart c3g-cbioportal.service` |
| Status | `systemctl --user status c3g-cbioportal-pod.service` |

Every other portal setting (`-e VAR=...`) is listed with its default at the top of [`entrypoint.sh`](entrypoint.sh) (`## CHANGE HERE ##`).

### Local test (laptop, no login, never on the VM)

```bash
podman build -t c3g_cbioportal_instance:dev -f Containerfile .
mkdir -p shared/{inbound,snapshots} scratch host
SHARED=./shared ./deploy/c3g-cbioportal-add.sh <study_folder> <report_folder>
SHARED=./shared SCRATCH_ROOT=./scratch IMAGE=c3g_cbioportal_instance:dev BUILD_CPUS= CHECK_CGROUPS=false SHARED_LABEL= \
  MEMORY=8g CBIO_REPORTS_URL=http://localhost:8090/reports ./deploy/c3g-cbioportal-check.sh
SHARED=./shared SHARED_LABEL= BUILD_CPUS= IMAGE=c3g_cbioportal_instance:dev ./deploy/c3g-cbioportal-promote.sh <id>
podman pod create --replace --name cbio-test -p 127.0.0.1:8080:8080 -p 127.0.0.1:8090:8090
podman run -d --pod cbio-test --name cbio-test-portal --stop-timeout=300 -e CBIO_AUTH=false -e CBIO_DB_SNAPSHOT=current \
  -e CBIO_REPORTS_URL=http://localhost:8090/reports -e CBIO_PORTAL_ORIGIN=http://localhost:8080 \
  -v ./host:/data:Z -v ./shared/snapshots:/snapshots:ro c3g_cbioportal_instance:dev
podman pod stop -t 300 cbio-test && podman pod rm cbio-test
```

<br/>

---

<br/>

## References

- C3G web-app-template: https://github.com/c3g/web-app-template
- cBioPortal: https://github.com/cBioPortal/cbioportal · https://docs.cbioportal.org
- Cerami E. *et al.* *Cancer Discovery* 2012;2(5):401–404.
- Gao J. *et al.* *Science Signaling* 2013;6(269):pl1.
- de Bruijn I. *et al.* *Cancer Research* 2023;83(23):3861–3867.

License: AGPL-3.0.
