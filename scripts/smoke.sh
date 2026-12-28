#!/usr/bin/env bash
# Smoke test a deployed environment: land each dataset's smoke fixtures in the real landing
# volume, wait for that dataset's job (file-arrival trigger) to process them, and check that each
# ended where the fixture says.
#
#   scripts/smoke.sh ENV
#
# Fixtures: datasets/<domain>/<table>/smoke/<loaded|rejected>/<file>, for deployed datasets (the
# folder has a job.yml). Each is landed as smoke_<run>_<file>, so runs never collide, in the
# folder the dataset's job.yml triggers on (/Volumes/<ENV>_<domain>/landing/files/<source>/<dataset>/).
# "loaded" fixtures must load (any rows merged are real rows in that environment: keep them
# fictional and idempotent); "rejected" fixtures must be rejected, with a reason file.
#
# Auth: the Databricks CLI's own (CI: DATABRICKS_HOST + github-oidc; locally a profile via
# DATABRICKS_CONFIG_PROFILE). Needs WRITE VOLUME and READ VOLUME on the landing volume.
# SMOKE_TIMEOUT (seconds, default 900) bounds the wait. No fixtures: nothing to do, exit 0.
set -euo pipefail

ENV_NAME="${1:?usage: smoke.sh ENV}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DATASETS="$ROOT/datasets"
TIMEOUT="${SMOKE_TIMEOUT:-900}"
RUN="${GITHUB_RUN_ID:-$(date -u +%Y%m%d%H%M%S)}"

[[ "$ENV_NAME" =~ ^[a-z][a-z0-9]*$ ]] || { echo "Error: ENV must be lower case, e.g. dev" >&2; exit 1; }

shopt -s nullglob
cases=("$DATASETS"/*/*/smoke/loaded/* "$DATASETS"/*/*/smoke/rejected/*)
if [ ${#cases[@]} -eq 0 ]; then
  echo "no smoke fixtures under datasets/*/*/smoke/; nothing to test"
  exit 0
fi

# One entry per case: "<expect>|<volume folder for this dataset>|<landed name>"
pending=()
for f in "${cases[@]}"; do
  rel="${f#"$DATASETS"/}"
  IFS=/ read -r domain table _ expect file <<<"$rel"
  job="$DATASETS/$domain/$table/job.yml"
  [ -f "$job" ] || { echo "skip     $domain/$table/smoke/$expect/$file (not deployed: no job.yml)"; continue; }
  # The trigger folder, e.g. /Volumes/${var.env}_sales/landing/files/crm/customers/
  url="$(sed -n 's|^ *url: *||p' "$job" | head -n 1)"
  ds="${url#*/landing/files/}"
  ds="${ds%/}"
  [ -n "$ds" ] && [ "$ds" != "$url" ] || { echo "Error: no file_arrival url in $job" >&2; exit 1; }
  vol="dbfs:/Volumes/${ENV_NAME}_${domain}/landing/files"
  name="smoke_${RUN}_${file}"
  databricks fs cp "$f" "$vol/$ds/$name" >/dev/null
  echo "landed   $domain/$table: $ds/$name (expect $expect)"
  pending+=("$expect|$vol|$ds|$name")
done

# Where did a landed file end up? Prints "<archive|rejected> <date folder>", or nothing yet.
# Looks in the two newest date folders: the loader's date can differ from ours around midnight.
outcome_of() {
  local vol="$1" ds="$2" name="$3" o d
  for o in archive rejected; do
    for d in $(databricks fs ls "$vol/_$o/$ds/" 2>/dev/null | sort | tail -n 2); do
      if grep -qx "$name" <<<"$(databricks fs ls "$vol/_$o/$ds/${d%/}/" 2>/dev/null)"; then
        echo "$o ${d%/}"
        return
      fi
    done
  done
}

deadline=$(($(date +%s) + TIMEOUT))
failed=0
while [ ${#pending[@]} -gt 0 ]; do
  still=()
  for p in "${pending[@]}"; do
    IFS='|' read -r expect vol ds name <<<"$p"
    read -r got day <<<"$(outcome_of "$vol" "$ds" "$name")"
    if [ -z "$got" ]; then
      still+=("$p")
      continue
    fi
    want="$expect"
    [ "$want" = loaded ] && want=archive
    if [ "$got" = "$want" ]; then
      echo "PASS     $ds/$name -> _$got"
    else
      echo "FAIL     $ds/$name -> _$got (expected $expect)"
      failed=1
    fi
    if [ "$got" = rejected ]; then
      echo "         reason: $(databricks fs cat "$vol/_rejected/$ds/$day/$name.reason.txt" 2>/dev/null | head -c 300)"
    fi
  done
  pending=("${still[@]+"${still[@]}"}")
  [ ${#pending[@]} -eq 0 ] && break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    for p in "${pending[@]}"; do
      IFS='|' read -r expect vol ds name <<<"$p"
      echo "FAIL     $ds/$name not processed within ${TIMEOUT}s (is the job deployed and unpaused?)"
    done
    exit 1
  fi
  sleep 20
done
exit "$failed"
