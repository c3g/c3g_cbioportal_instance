# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repository is

A private [cBioPortal](https://www.cbioportal.org/) 7.1.2 deployment for C3G client studies (GRCh38), built on the conventions of [c3g/web-app-template](https://github.com/c3g/web-app-template). One all-in-one image holds the cBioPortal webapp, ClickHouse, MongoDB, session-service and a small report gatekeeper; `entrypoint.sh` supervises them.

The same image runs in **two roles, as two rootless podman pods on one VM**:

- **builder pod** (`c3g-cbioportal-build`, made per build by a script, capped): imports studies into a ClickHouse database and publishes it as a **snapshot**. Never serves.
- **host pod** (`c3g-cbioportal`, systemd, uncapped): serves the promoted snapshot, with its own OPA container for study access. Never imports.

Studies hold patient sequencing data: never deploy with login off, and never commit client names, sample identifiers or real access groups.

## Documentation layout

- `README.md` — the operator runbook, for whoever runs the instance on a ready VM: How it works (diagram + 7 numbered steps), Building, Hosting, Who can see what, Resources, Commands (a manual: what each command does + a flags/defaults table). Keep that order and the copy-paste style (where each step runs, then the exact commands). The AI notice at the top stays.
- `README.md`'s `_Last Modified:_` line is updated by a local (untracked) pre-commit hook; keep the line.
- `overview.svg` is the source of `overview.png`; after editing it re-render with `rsvg-convert -z 1.5 -o overview.png overview.svg`. Its numbered badges match the README's "How it works" steps.
- Script and unit headers carry a `### How to run: ###` block and `## CHANGE HERE ##` markers on per-site settings. When a flag, default or path changes, update the header, the README step and the README Commands table together.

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
- **The builder is capped, the host is not.** Keep the builder's own cores, hard memory limit with no swap, low CPU weight, `oom-score-adj`, and the cgroup-v2 delegation check in `c3g-cbioportal-build.sh`: without delegated controllers the caps silently do nothing.

## Reports

- One report type = one row of `config/report_types.tsv` (suffix ending `.html` or `.pdf`). Files are named `<SAMPLE_ID or PATIENT_ID><suffix>`, matched with or without the `ID_TAGS` tag (`-T`). Every type is optional per study.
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
- `CBIO_AUTHZ=cbioportal` (cBioPortal's own users table, `/data/access/users.tsv`) is dormant: keep it working, off by default.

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
- End to end: README "Local test" (dev image, no login). On a macOS podman machine there is no cpuset controller, so it needs `BUILD_CPUSET= CHECK_CGROUPS=false SHARED_LABEL=`; ClickHouse "Cannot quickly remove directory" errors there are bind-mount noise. Public datahub tarballs may be unavailable: `study_es_0` from the `cbioportal/cbioportal:7.1.2` image works once its resource, gsva and gene-panel files are removed.
- Tracked files carry no personal paths, hostnames, client names or sample ids: use `/Path/to/YOUR/...`-style placeholders and env vars without personal defaults.
