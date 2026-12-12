#!/bin/bash
set -u

lastLogfile="/var/log/check-last.log"
# restic's output of the current attempt, classified before it is appended to
# the last log.
attemptLogfile="/var/log/check-attempt.log"
# Seconds between a check that failed on the backend alone and its one retry.
readonly CHECK_RETRY_DELAY="${CHECK_RETRY_DELAY:-300}"
# Prefix of the line logged for a check that failed on the backend alone.
# Alerting may match it, like "Check Successful" and "Check Failed".
readonly TRANSPORT_MSG="Check Transport Error"

copyErrorLog() {
  cp "$lastLogfile" /var/log/check-error-last.log
}

logLast() {
  echo "$1" >> "$lastLogfile"
}

runCheck() {
  if [[ -n "${RESTIC_DATA_SUBSET:-}" ]]; then
    restic check --read-data-subset="${RESTIC_DATA_SUBSET}" > "$attemptLogfile" 2>&1
  else
    restic check > "$attemptLogfile" 2>&1
  fi
}

# Exits 0 when the failed attempt in $attemptLogfile is a backend outage rather
# than a finding about the repository: either restic could not open it at all,
# or every pack that failed to download read back intact on restic's own second
# attempt. Every line must be known noise or one of those two signatures; any
# other line -- a pack with errors, a tree that does not load, a lock, a wrong
# password, output never seen before -- makes it a real failure. Unknown output
# counts as damage until proven otherwise.
isTransportFailure() {
  local line failedPacks=() recoveredPacks=() openFailed=false
  while IFS= read -r line; do
    case "$line" in
      "" | "using temporary cache in "* | "create exclusive lock for repository" | "load indexes" \
        | "check all packs" | "check snapshots, trees and blobs" | "["*"]"*"%"* \
        | "read "*" bytes"*"of data packs" | "no errors were found" \
        | "rclone: "* | *" returned error, retrying after "* | *" operation successful after "* \
        | "The repository is damaged and must be repaired."* | "Fatal: repository contains errors")
        ;;
      "Fatal: unable to open repository at "*)
        openFailed=true
        ;;
      "Load(<data/"*">"*") failed: "*)
        line="${line#Load(<data/}"
        failedPacks+=("${line%%>*}")
        ;;
      "check successful on second attempt, original error "*"<data/"*">"*)
        line="${line#*<data/}"
        recoveredPacks+=("${line%%>*}")
        ;;
      *)
        return 1
        ;;
    esac
  done < "$attemptLogfile"

  if [[ $openFailed == true ]]; then
    return 0
  fi
  [[ ${#recoveredPacks[@]} -gt 0 ]] || return 1
  local pack
  for pack in "${failedPacks[@]}"; do
    [[ " ${recoveredPacks[*]} " == *" ${pack} "* ]] || return 1
  done
}

if [[ -f "/hooks/pre-check.sh" ]]; then
    echo "Starting pre-check script ..."
    if ! /hooks/pre-check.sh; then
      echo "pre-check script failed. Exit 1"
      exit 1
    fi
else
    echo "Pre-check script not found ..."
fi

start=$(date +%s)
rm -f "$lastLogfile"
echo "Starting Check at $(date +"%Y-%m-%d %H:%M:%S")"
echo "Starting Check at $(date)" >> "$lastLogfile"
logLast "CHECK_CRON: ${CHECK_CRON:-}"
logLast "RESTIC_DATA_SUBSET: ${RESTIC_DATA_SUBSET:-}"
logLast "RESTIC_REPOSITORY: ${RESTIC_REPOSITORY}"

# Do not save full check log to logfile but to check-last.log
runCheck
checkRC=$?
cat "$attemptLogfile" >> "$lastLogfile"
# A backend outage is retried once; a second failure of any kind is final, so
# a backend that stays down still ends in "Check Failed".
if [[ $checkRC -ne 0 ]] && isTransportFailure; then
    echo "${TRANSPORT_MSG} with Status ${checkRC}, retrying in ${CHECK_RETRY_DELAY} seconds"
    logLast "${TRANSPORT_MSG} with Status ${checkRC}, retrying in ${CHECK_RETRY_DELAY} seconds"
    restic unlock >> "$lastLogfile" 2>&1
    sleep "$CHECK_RETRY_DELAY"
    runCheck
    checkRC=$?
    cat "$attemptLogfile" >> "$lastLogfile"
fi
rm -f "$attemptLogfile"
logLast "Finished check at $(date)"
if [[ $checkRC -eq 0 ]]; then
    echo "Check Successful"
else
    echo "Check Failed with Status ${checkRC}"
    restic unlock
    copyErrorLog
fi

end=$(date +%s)
echo "Finished Check at $(date +"%Y-%m-%d %H:%M:%S") after $((end-start)) seconds"

if [[ -f "/hooks/post-check.sh" ]]; then
    echo "Starting post-check script ..."
    /hooks/post-check.sh "$checkRC"
else
    echo "Post-check script not found ..."
fi

# Report the run to the caller like /bin/backup does: the check's status.
exit "$checkRC"
