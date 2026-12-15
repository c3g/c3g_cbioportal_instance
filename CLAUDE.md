# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repository is

A private [cBioPortal](https://www.cbioportal.org/) 7.1.2 deployment for C3G client studies (GRCh38), built on the conventions of [c3g/web-app-template](https://github.com/c3g/web-app-template). One all-in-one image holds the cBioPortal webapp, ClickHouse, MongoDB, session-service and a small report gatekeeper; `entrypoint.sh` supervises them.

The same image runs in **two roles, as two rootless podman pods on one VM**:

- **builder pod** (`c3g-cbioportal-build`, made per build by a script, capped): imports studies into a ClickHouse database and publishes it as a **snapshot**. Never serves.
- **host pod** (`c3g-cbioportal`, systemd, uncapped): serves the promoted snapshot, with its own OPA container for study access. Never imports.

Studies hold patient sequencing data: never deploy with login off, and never commit client names, sample identifiers or real access groups.

## README.md: the operator runbook

Its current shape was agreed over several review rounds. Change the content asked for; keep the shape, order and wording of everything else unless asked.

**Reader and scope**

- For whoever runs the instance, starting from an empty, ready VM: never document VM essentials (OS, podman, users, DNS). Assume nothing from an earlier or test VM exists: every clone, folder and file a step needs is created by an earlier step, starting with `git clone`.
- Copy-paste first. Each step says where it runs (the VM, or the HPC (Narval / Cardinal), and from which folder), gives only the essentials in one or two lines, then the exact commands. Each setup action appears once (the repo is cloned in Building Start; later steps point back to it).
- Commands use the scripts' default paths, so they need no extra settings. Inputs the operator supplies are placeholders (`/path/to/your/cohort/cbioportal_study/`, `<VM>`, `<id>`). Say where a placeholder's value comes from (e.g. `<cancer_study_identifier>` from `meta_study.txt`).
- Short and plain: no intro summary, motivation, open questions or maintainer notes (those belong in this file).

**Section order** (`##` sections separated by `<br/>`, `---`, `<br/>`)

1. Title, `_Last Modified:_` line (updated by a local, untracked pre-commit hook: keep it), `**Authors:**`.
2. The AI notice, verbatim and alone: `> ⚠️ AI-slop. This README and the code in this repo (entrypoint.sh, reports_server.py, Containerfile, run.sh, deploy/, the OPA policy) were written with an AI assistant (Claude, Anthropic).`
3. **How it works**: `overview.png` and its source line, one sentence on the two pods, the 7 numbered steps (one or two lines each, matching the diagram's badges), then the "Layout on the VM" tree.
4. **Building**: "Where each step runs" and the "First time / Every new cohort" order; `### Start` (once, empty VM: clone, `podman login`, pull, `mkdir`); `### 0.` on the HPC (`add.sh`: clone there, example with `/path/to/...` folders, the resulting folder tree, the report-naming table, update/remove notes); `### 1.` back on the VM (check + build in `tmux`, sample output as `#` comments); `### 2. Promote`; `### 3. Go live`; `### 4. Give access`; `### Incremental builds` (status table, when a full build runs, time per sample).
5. **Hosting**: one line on what must exist already, then `### 1.`–`### 5.`: secrets, OPA files (cloned and copied from `c3g-opa-policies`, never from this repo's example), units, start, stop / restart.
6. **Who can see what**: only the two files in `~/cbioportal/opa/` (`authz.rego`, `data.json`) copied from `c3g-opa-policies` (edit there, not on the VM): files table, example `data.json`, where `<cancer_study_identifier>` comes from, pull → copy → `sync-access`, a "To… / Do" table, fail-closed notes, one "Coming next" line.
7. **Resources**: only the 1,000-samples / ~50-cohorts projection table with its notes, and image / repo size.
8. **Commands**, last, as a manual: one `###` per command with what it does (two or three sentences), a usage line, then a `Flag / variable | Default | Meaning` table; then the `entrypoint.sh` subcommands, health / OPA checks, `systemctl` units and actions, and `### Local test`.
9. **References** and the license line.

**Style and upkeep**

- Tables over prose for lists of flags, statuses, report types or actions. Bold only the key fact of a sentence.
- Link to other sections (`[Hosting](#hosting)`) instead of repeating them.
- `overview.svg` is the source of `overview.png`; re-render with `rsvg-convert -z 1.5 -o overview.png overview.svg`. Its numbered badges match "How it works".
- Script and unit headers carry a `### How to run: ###` block and `## CHANGE HERE ##` markers on per-site settings. When a flag, default, path or step changes, update together: the header, the README step, the Commands table, and the diagram if a numbered step changes.

## Files

- `entrypoint.sh` — every role and subcommand: `check`, `build` (builder); `start`, `sync-now`, `sync-access`, `studies`, `snapshots`, `healthcheck` (host); `promote`. Every setting (`-e VAR=...`) is listed with its default at the top.
- `cohort_plan.py` — fingerprints cohorts, writes/verifies the build plan, generates report resource files, puts reports into a snapshot. **Python standard library only**: it runs inside the image with `python3 -I`.
- `reports_server.py` — the report gatekeeper (port 8090, nginx `/reports/`). Stdlib only.
- `deploy/c3g-cbioportal-{add,check,build,promote}.sh` — operator scripts (data in → plan + build → promote). `add.sh` must stay **bash 3.2** compatible (it runs on macOS and on HPC login nodes); the others run on the VM.
- `deploy/*.service` — systemd user units: the pod unit (network + ports), the OPA unit, the portal unit.
- `config/` — `clickhouse-*.xml` and `report_types.tsv`, copied into the image.
- `opa/c3g_cbioportal/` — an **example** policy + data and their `opa test` suite. The real files live in the private `c3g-opa-policies` repo.
- `run.sh` — the host pod without systemd. `.github/workflows/publish-container.yml` — the image build.

## Data flow and invariants

- **Drop folder** (`~/cbioportal` by default; `SHARED`): `inbound/<cohort>/` = one complete cBioPortal study (`meta_study.txt`) with its reports flat in `inbound/<cohort>/reports/`; `snapshots/<id>/` = built databases, `READY` written last; `snapshots/CURRENT` = the id to serve, written only by `promote`. The host mounts only `snapshots/`, read-only.
- **The builder never writes to `inbound/`.** It mounts the drop folder **once** so `cohort_plan.py snapshot-reports` can hard-link reports into the snapshot (two bind mounts of the same file system refuse `link()` with `EXDEV`; it then falls back to copying). Because snapshots share inodes with `inbound/`, a report must be replaced by writing a new file (rsync, `add.sh`), never overwritten in place.
- **Snapshots are immutable once `READY`.** Only one ClickHouse server may use a data folder, so the host copies the snapshot to its local `/data/clickhouse` and switches in place at `CBIO_SYNC_TIMES` (keeping `clickhouse.prev`). ClickHouse never runs in the drop folder. `CBIO_DATA_DIR` must be `/data` in both roles: ClickHouse's internal symlinks are absolute.
- **Incremental builds** (`check` → plan → `build`): a cohort's fingerprint is the sha256 of every file of its study folder plus every report. The base is always `CURRENT`, never an unpromoted snapshot. `NEW`/`CHANGED` cohorts are (re-)imported **whole**; `SAME` are kept; `REMOVED` are removed. The build re-verifies the plan before importing and checks the database's study set equals the plan afterwards.
- **What forces a full rebuild** (hours at ~1,000 samples — treat as a breaking change): any key of `plan_config()` changing (image id, cBioPortal version, report URL, report-types digest, data dir), **any byte of `config/report_types.tsv`** (comments included), or a change to how `study_files()` / `report_files()` hash.
- **`config/clickhouse-config.xml` must keep `<remote_servers><default>`.** cBioPortal's remove-study uses `clusterAllReplicas('default', …)`; without it every re-import or removal fails, while full builds (which never delete) still pass.
- **The builder is capped, the host is not.** Keep the builder's CPU cap (`BUILD_CPUS`, `--cpus`), hard memory limit with no swap, low CPU weight, `oom-score-adj`, and the cgroup-v2 delegation check in `c3g-cbioportal-build.sh`: without delegated controllers the caps silently do nothing.
- **`BUILD_CPUS` default = ~90% of the target VM's cores, rounded down** (`nproc` 4 → 3, 8 → 7, 16 → 14). Whenever the builder is changed or the VM's core count changes, set the literal default (`## CHANGE HERE ##`) in `check.sh`, `build.sh` and `promote.sh` and in the README Commands tables, together. Current target: a 4-vCPU VM → `3`. Own cores (`BUILD_CPUSET`) stay optional: they need the `cpuset` controller delegated by an admin (`/etc/systemd/system/user@.service.d/delegate.conf`).

## Reports

- One report type = one row of `config/report_types.tsv` (suffix ending `.html` or `.pdf`). Files are named `<SAMPLE_ID or PATIENT_ID><suffix>`, matched with or without the `ID_TAGS` tag (`-T`). Every type is optional per study.
- **MoH naming:** `<P>-T<n>` is a tumour group (one tumour + normal; top-ups keep the number) and is the cBioPortal SAMPLE_ID; every tumour's DNA is `<P>-DT`, so oncoanalyser's ORANGE and Djerba files carry no group. `add.sh` renames `<P>-DT<suffix>` to the enclosing `<P>-T<n>/` folder (`GROUP_TAG`). Never link these through PATIENT_ID: one report would show on every tumour of the patient.
- `add.sh` flattens reports into one folder: one name found twice is one file if identical (Djerba's copy in `results/`), else it stops.
- `OPEN_BY_DEFAULT=true` is what gives a type its own patient-view tab in cBioPortal 7.1.2 (`PRIORITY` = tab order); `false` only lists it under "Files & Links".
- Resource files (`data_resource_*.txt`) are written into a **staging copy** (symlinks to the study files); the study folder is never edited. A study that ships its own resource files is imported as is.
- **PDF URLs end in `/view`.** cBioPortal's resource tab takes the text after the last `.` of the URL path as the file type and, for `pdf`, frames Google's Docs viewer instead of the URL — which cannot log in and must never receive patient reports. Re-check after every cBioPortal upgrade.
- `reports_server.py` serves a file only when `GET /api/studies/<id>` with the viewer's own session cookie answers 200. HTML is served under a CSP sandbox; PDFs (which browsers won't show sandboxed) are limited by `frame-ancestors`.

## Authentication & authorization (template Tier 3b shape)

- **Login:** cBioPortal's own OIDC client against COmanage / CILogon. The person's groups come from the token's `groups` claim (`jwt-roles-path=groups`, `filter_groups_by_appname=false`). No oauth2-proxy.
- **Decision:** the app's OPA container, policy `c3g_cbioportal/authz`, rule `study_access` → `{study_id: [groups]}`. It is not asked per request: `entrypoint.sh` writes OPA's answer into `cancer_study.groups` at host start, after each snapshot switch, at each `CBIO_SYNC_TIMES`, and on `sync-access`, then clears cBioPortal's cache.
- **Fail closed:** a study OPA doesn't list — or every study when OPA doesn't answer — gets `OPA_DENY_GROUP` (`C3G_OPA_DENY`). That group must never exist in COmanage.
- **`data.json` has no outer app key** (`{"admin_groups": [...], "study_groups": {...}}`): OPA nests data under its folder name, so load it with the `c3g_cbioportal:` path prefix (as the OPA unit does) or from the parent folder. Run `opa test opa/ -v` from the repo root, never from the policy folder.
- `c3g-opa-policies` is **private**: never quote its real group names or rules in this repo.
- **Debugging login:** cBioPortal's "You are not authorized to access this resource" right after login is an OIDC login failure, not study access — read `error=` on the callback URL (browser HAR; Spring doesn't log it), e.g. CILogon `access_denied` when the identity isn't linked to an Active CO Person. A missing `groups` claim does not fail login; the person just sees no studies.
- **OPA is the only access path.** The old mode (cBioPortal's own users table from `users.tsv` + the `groups:` line in `meta_study.txt`) was removed; don't bring it back. `CBIO_AUTHZ` is gone too: `entrypoint.sh` still accepts `CBIO_AUTHZ=opa` (the VM's cloud-init copy of the unit passes it) and refuses any other value.

## Deployment, and deviations from web-app-template

- Rootless podman, systemd user units in `podman generate systemd` shape (no Quadlet): the pod unit owns network and ports (`8080` portal, `8090` reports, `127.0.0.1:8181` OPA); OPA and portal join it with `--pod-id-file`.
- Podman ≥ 4.4 with **pasta** (podman 6 removed slirp4netns, which the template still documents). The builder pod uses `pasta:--map-host-loopback=169.254.1.2` to reach the host's OPA for optional warnings.
- Secrets are podman secrets prefixed `C3G_CBIOPORTAL_`, passed `type=env`. Autoupdate label as in the template. `--stop-timeout 300`: ClickHouse needs time to stop cleanly.
- Deviations needing maintainer sign-off: ClickHouse + MongoDB inside the container instead of the shared Postgres; two pods (builder made by a script, not a unit); OPA's decision synced into the database instead of asked per request; the 300 s stop timeout.
- Never run `systemd-analyze --user verify` on a host whose user manager is in use: it replaces the manager's private socket and `systemctl --user` then refuses connections (fix: restart `user@<uid>.service`).

## Releases and images

- The workflow builds only on a **published GitHub Release**, tagging `latest` and the release version; hosts pick `latest` up through podman auto-update. amd64 only.
- Build in Docker format (buildah `oci: false`, the default): the OCI format drops the image `HEALTHCHECK`.
- A new image id makes the next build a full rebuild. A cBioPortal version change also needs a new snapshot before a host will serve it, so pin hosts to the previous release tag until that snapshot is promoted.

## Before committing

- `bash -n` on changed shell scripts, `python3 -m py_compile cohort_plan.py reports_server.py`, `opa test opa/ -v`.
- End to end: README "Local test" (dev image, no login). On a macOS podman machine it needs `BUILD_CPUS= CHECK_CGROUPS=false SHARED_LABEL=`; ClickHouse "Cannot quickly remove directory" errors there are bind-mount noise. Public datahub tarballs may be unavailable: `study_es_0` from the `cbioportal/cbioportal:7.1.2` image works once its resource, gsva and gene-panel files are removed.
- Tracked files carry no personal paths, hostnames, client names or sample ids: use `/Path/to/YOUR/...`-style placeholders and env vars without personal defaults.
