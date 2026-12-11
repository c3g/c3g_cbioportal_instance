#!/bin/bash
################################################################################
### c3g_cbioportal_instance - put one cohort (study + its reports) into the drop folder in ONE transfer (README "Building")
###   - the study folder           -> <shared>/inbound/<folder>/            (a mirror: files not in the study folder go)
###   - every report found under the given folders (PCGR, ORANGE, IF staining, Djerba: config/report_types.tsv),
###     searched recursively, so the pipeline output folders can be given as they are (e.g. <id>/orange/<id>.orange.pdf);
###     a reports/ folder inside the study folder is searched too. <P>-DT<suffix> under a <P>-T<n>/ folder is copied as
###     <P>-T<n><suffix>: MoH names every tumour of a patient <P>-DT, the group folder says which tumour (= SAMPLE_ID).
###     One name found twice: same content = one file (e.g. Djerba's copy in results/), different content = it stops
###                                -> <shared>/inbound/<folder>/reports/    (flat; holds exactly those reports
###                                   afterwards, so reports of dropped samples go away)
### SHARED = the drop folder: a local path (on the VM) or user@host:path (rsync over ssh, e.g. straight from the HPC
### where the pipeline ran - nothing is staged on the VM). Symlinks are copied as the files they point to.
### Other cohorts are never touched; removing a cohort stays manual (delete its folder, README "Building").
### Shows what it will do and asks first (--yes = no question). Linking reports to samples (SAMPLE_ID / PATIENT_ID,
### with or without -T) is done and shown by the check; this script only copies.
### Then: the check + build (deploy/c3g-cbioportal-check.sh, on the VM). CHECK=true runs it right away (local SHARED).
### bash 3.2 compatible (macOS) - needs rsync (and ssh for a remote SHARED).
################################################################################
set -euo pipefail

## CHANGE HERE ##
GROUP_TAG=${GROUP_TAG--DT}                                   ## CHANGE HERE ## <P><GROUP_TAG> under <P>-T<n>/ -> <P>-T<n>; "" = no renaming
SHARED=${SHARED:-${HOME}/cbioportal}                         ## CHANGE HERE ## drop folder: /path (on the VM) or user@VM:cbioportal
REPO=$(cd "$(dirname "$0")/.." && pwd)
REPORT_TYPES=${REPORT_TYPES:-${REPO}/config/report_types.tsv}   # same file as in the image
CHECK=${CHECK:-false}                                        # true = run deploy/c3g-cbioportal-check.sh afterwards

DIVIDER="=================================="; DIVIDER=$DIVIDER$DIVIDER
SAFE_ID_RE='^[A-Za-z0-9][A-Za-z0-9_.-]*$'
die() { echo -e "ERROR: $*" >&2; exit 1; }
copy_name() {   # copy_name <absolute path> <suffix>: the file's name in reports/ (renamed to its <P>-T<n> group, if any)
  local b id p g
  b=$(basename "$1"); id=${b%"$2"}
  if [ -z "${GROUP_TAG}" ] || [ "${id%"${GROUP_TAG}"}" == "${id}" ]; then echo "${b}"; return; fi
  p=${id%"${GROUP_TAG}"}
  g=$(dirname "$1" | tr '/' '\n' | awk -v p="${p}-T" 'index($0, p) == 1 && substr($0, length(p) + 1) ~ /^[0-9]+$/' | tail -1)
  echo "${g:-${id}}$2"
}
usage() {
  echo "Usage: SHARED=<drop folder | user@VM:drop/folder> $0 [--yes] <study_folder> [<report_folder> ...]"
  echo "  <report_folder>: searched recursively for the report types of ${REPORT_TYPES}."
  echo "                   None given and no reports/ in the study folder = inbound/<folder>/reports/ on the VM is left as it is."
}

YES=""
if [ "${1:-}" == "--yes" ]; then YES=--yes; shift; fi
[ $# -ge 1 ] || { usage; exit 1; }
STUDY=${1%/}; shift
[ -d "${STUDY}" ] || die "${STUDY} is not a folder"
[ -f "${STUDY}/meta_study.txt" ] || die "${STUDY} has no meta_study.txt - give the pipeline's cBioPortal study folder"
STUDY=$(cd "${STUDY}" && pwd)
FOLDER=$(basename "${STUDY}")
SID=$(sed -n 's/^cancer_study_identifier:[[:space:]]*//p' "${STUDY}/meta_study.txt" | tr -d '[:space:]')
[[ "${FOLDER}" =~ ${SAFE_ID_RE} ]] || die "folder name '${FOLDER}': letters, digits, _ . - only (and not starting with _ . -)"
[ -n "${SID}" ] || die "no cancer_study_identifier in ${STUDY}/meta_study.txt"
[[ "${SID}" =~ ${SAFE_ID_RE} ]] || die "cancer_study_identifier '${SID}': letters, digits, _ . - only"
[ -r "${REPORT_TYPES}" ] || die "${REPORT_TYPES} not found (REPORT_TYPES)"
for d in "$@"; do [ -d "${d}" ] || die "report folder ${d} not found"; done
command -v rsync > /dev/null || die "rsync not found"
N_GIVEN=$#
SEARCH=("$@")
[ ! -d "${STUDY}/reports" ] || SEARCH+=("${STUDY}/reports")

## Drop folder: local or remote (user@host:path)
REMOTE=0; RHOST=""; RPATH=${SHARED}
case "${SHARED}" in
  /*|./*|../*) ;;
  *:*) REMOTE=1; RHOST=${SHARED%%:*}; RPATH=${SHARED#*:} ;;
esac
on_drop() {   # on_drop <shell test / command on paths under the drop folder, already quoted>
  if [ "${REMOTE}" -eq 1 ]; then ssh "${RHOST}" "$1"; else bash -c "$1"; fi
}
q() { printf '%q' "${RPATH}/$1"; }
on_drop "test -d $(q inbound)" \
  || die "${SHARED}/inbound not found (SHARED = the drop folder: inbound/ snapshots/)"

## The cohort as it should be on the VM, as symlinks in a temp folder: the study's entries + reports/ (flat)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/c3g-cbioportal-add.XXXXXX")
trap 'rm -rf "${TMP}"' EXIT
COHORT=${TMP}/${FOLDER}
mkdir "${COHORT}"
for entry in "${STUDY}"/*; do
  [ "$(basename "${entry}")" == "reports" ] || ln -s "${entry}" "${COHORT}/"
done
N_REPORTS=0; COUNTS=""; DUPS=""; RENAMED=0; UNGROUPED=""
if [ ${#SEARCH[@]} -gt 0 ]; then
  mkdir "${COHORT}/reports"
  while IFS=$'\t' read -r suffix label; do
    n=0
    while IFS= read -r -d '' f; do
      b=$(basename "${f}")
      case "${b}" in .*) continue ;; esac
      abs="$(cd "$(dirname "${f}")" && pwd)/${b}"
      name=$(copy_name "${abs}" "${suffix}")
      if [ -L "${COHORT}/reports/${name}" ]; then
        prev=$(readlink "${COHORT}/reports/${name}")
        [ "${abs}" -ef "${prev}" ] || cmp -s "${abs}" "${prev}" || DUPS="${DUPS}  ${name}: ${abs} and ${prev}\n"
        continue
      fi
      ln -s "${abs}" "${COHORT}/reports/${name}"
      n=$((n + 1))
      if [ "${name}" != "${b}" ]; then RENAMED=$((RENAMED + 1))
      elif [ -n "${GROUP_TAG}" ] && [ "${b%"${GROUP_TAG}${suffix}"}" != "${b}" ]; then UNGROUPED="${UNGROUPED}     ${abs}\n"; fi
    done < <(find -L "${SEARCH[@]}" -type f -name "*${suffix}" -print0 2>/dev/null)
    N_REPORTS=$((N_REPORTS + n))
    COUNTS="${COUNTS}${COUNTS:+, }${label} ${n}"
  done < <(awk -F'\t' '!/^#/ && NF >= 3 && $1 != "RESOURCE_ID" {l = $3; sub(/ [Rr]eport$/, "", l); print $2 "\t" l}' "${REPORT_TYPES}")
  [ -z "${DUPS}" ] || die "two different reports with the same file name (they go into one flat folder):\n${DUPS}"
  if [ "${N_REPORTS}" -eq 0 ]; then
    [ "${N_GIVEN}" -eq 0 ] || die "no report (${REPORT_TYPES}) found under: $* - nothing copied.
       Leave the report folders out to keep inbound/${FOLDER}/reports/ on the VM as it is."
    rmdir "${COHORT}/reports"
  fi
fi

## What it will do
if on_drop "test -d $(q "inbound/${FOLDER}")"; then st_now="REPLACED (mirror: files not in ${STUDY} are deleted there)"; else st_now="NEW"; fi
KEEP_REPORTS=()
if [ "${N_REPORTS}" -eq 0 ]; then
  rp_now="left as it is (no report found or given)"
  KEEP_REPORTS=(--exclude /reports/)
else
  old=$(on_drop "ls -A $(q "inbound/${FOLDER}/reports") 2>/dev/null | wc -l" | tr -d '[:space:]')
  rp_now="${N_REPORTS} report(s): ${COUNTS}$([ "${old:-0}" -eq 0 ] || echo " - REPLACES the ${old} file(s) there")"
fi
echo -e "\n ${DIVIDER} \n Study ${SID} (folder ${FOLDER}) -> ${SHARED}/inbound/ \n"
echo "   inbound/${FOLDER}/           ${st_now}"
echo "   inbound/${FOLDER}/reports/   ${rp_now}"
[ "${RENAMED}" -eq 0 ] || echo "   ${RENAMED} report(s) renamed <P>${GROUP_TAG} -> <P>-T<n> (their group folder)"
if [ -n "${UNGROUPED}" ]; then
  echo "   WARNING: no <P>-T<n> folder above these, copied as named (linked only to a sample or patient of exactly that id):"
  printf '%b' "${UNGROUPED}"
fi
echo "   Which sample each report is linked to (SAMPLE_ID / PATIENT_ID, with or without -T): shown by the check."
echo
if [ "${YES}" != "--yes" ]; then
  [ -t 0 ] || die "no terminal to ask for confirmation - run it in a terminal, or pass --yes"
  read -r -p "Copy? [y/N] " ans || ans=""
  [[ "${ans}" =~ ^[Yy]([Ee][Ss])?$ ]] || { echo "Nothing copied"; exit 1; }
fi

## One rsync (-rLt: files, folders, times; symlinks copied as the files they point to; permissions NOT copied, so
## setgid / group-only modes of HPC folders never reach the drop folder; --delete only inside this cohort's folder).
## rsync writes each changed file as a new file, so a report a snapshot hard-links to is never changed in place.
echo -e "\n ${DIVIDER} \n Copy inbound/${FOLDER}/ \n"
rsync -rLt --delete --exclude '.*' ${KEEP_REPORTS[@]+"${KEEP_REPORTS[@]}"} "${COHORT}/" "${SHARED}/inbound/${FOLDER}/"

echo -e "\n ${DIVIDER} \n Done: ${SID} is in ${SHARED}/inbound/${FOLDER}/."
echo " Next, on the VM inside tmux (shows NEW / CHANGED + reports per type, asks, builds; PROMOTE=true promotes after):"
echo "   ./deploy/c3g-cbioportal-check.sh"
echo " A NEW study is hidden until it is in ~/cbioportal/opa/data.json (README 'Who can see what')."
if [ "${CHECK}" == "true" ]; then
  [ "${REMOTE}" -eq 0 ] || die "CHECK=true needs a local SHARED (run the check on the VM)"
  exec env SHARED="${SHARED}" "${REPO}/deploy/c3g-cbioportal-check.sh"
fi


### How to run: ###
# (from the repo root; <study_folder> = the pipeline's cBioPortal study folder, <oncoanalyser_output> /
#  <pcgr_output> = folders holding the reports anywhere below them)
# SHARED=<user>@<VM>:cbioportal ./deploy/c3g-cbioportal-add.sh <study_folder> <oncoanalyser_output> <pcgr_output>   # on the HPC (Narval / Cardinal)
# ./deploy/c3g-cbioportal-add.sh <study_folder> <report_folder> ...    # on the VM (SHARED defaults to ~/cbioportal)
# CHECK=true ./deploy/c3g-cbioportal-add.sh ...                        # + the check / build right after (on the VM, in tmux)
# ./deploy/c3g-cbioportal-add.sh <study_folder>                        # study only, inbound/<folder>/reports/ left as it is
# Several studies: while read -r s; do SHARED=... ./deploy/c3g-cbioportal-add.sh --yes "$s" <report_folder>; done < studies.txt
