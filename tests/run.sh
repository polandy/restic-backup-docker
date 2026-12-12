#!/usr/bin/env bash
# Runs every test against the given image and reports each one, so a run
# against an older build shows exactly which behaviour it lacks.
#   tests/run.sh <image>
set -u -o pipefail

readonly IMAGE="${1:?usage: tests/run.sh <image>}"
readonly RUN_ID="restic-test-$$"
readonly WORK_DIR="$(mktemp -d)"
readonly FIXTURES="$(cd "$(dirname "$0")" && pwd)/fixtures"
readonly RESTIC_EXIT_WRONG_PASSWORD=12

failed=()

# Volumes are found by their run prefix: new_volume runs in a $(...) subshell,
# so it cannot record them in a variable of this shell.
cleanup() {
    docker volume ls -q --filter "name=^${RUN_ID}-" | xargs -r docker volume rm > /dev/null
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# A fresh, empty named volume for a repository under /repo.
new_volume() {
    local name="${RUN_ID}-$1"
    docker volume create "$name" > /dev/null
    echo "$name"
}

# docker run with the variables every test needs; extra args before the image.
run() {
    docker run --rm -e RESTIC_PASSWORD=smoke -e RESTIC_TAG=smoke "$@"
}

# Sets $out and $rc from a command.
capture() {
    out="$("$@" 2>&1)"
    rc=$?
}

expect_rc() {
    if [[ $rc -ne $1 ]]; then
        echo "  expected exit status $1, got $rc"
        echo "$out" | sed 's/^/  | /'
        return 1
    fi
}

expect_nonzero_rc() {
    if [[ $rc -eq 0 ]]; then
        echo "  expected a non-zero exit status, got 0"
        echo "$out" | sed 's/^/  | /'
        return 1
    fi
}

expect_out() {
    if ! grep -qF -- "$1" <<< "$out"; then
        echo "  expected output containing: $1"
        echo "$out" | sed 's/^/  | /'
        return 1
    fi
}

test_tools() {
    capture run --entrypoint sh "$IMAGE" -c \
        'restic version && rclone version && sqlite3 --version && pg_dumpall --version && bash --version && jq --version'
    expect_rc 0 || return 1
    # The removed, unpinned tools must stay out of the image.
    local tool
    for tool in calcardbackup mail curl docker; do
        capture run --entrypoint sh "$IMAGE" -c "command -v $tool || echo ABSENT"
        expect_out ABSENT || return 1
    done
}

test_missing_repo_init() {
    local vol
    vol=$(new_volume init)
    capture run -v "$vol:/repo" -e RESTIC_REPOSITORY=/repo/r -e RESTIC_INIT_REPO=true "$IMAGE" restic cat config
    expect_rc 0
}

test_missing_repo_without_init() {
    local vol
    vol=$(new_volume noinit)
    capture run -v "$vol:/repo" -e RESTIC_REPOSITORY=/repo/r "$IMAGE" echo CMD_REACHED
    expect_rc 1 || return 1
    expect_out "does not exist and RESTIC_INIT_REPO is not true" || return 1
    # The repository volume must still be empty: an empty listing, positively read.
    capture run -v "$vol:/repo" --entrypoint sh "$IMAGE" -c 'echo "entries=$(ls -A /repo | wc -l)"'
    expect_out "entries=0"
}

test_wrong_password() {
    local vol
    vol=$(new_volume wrongpw)
    capture run -v "$vol:/repo" -e RESTIC_REPOSITORY=/repo/r --entrypoint restic "$IMAGE" init
    expect_rc 0 || return 1
    capture docker run --rm -v "$vol:/repo" -e RESTIC_REPOSITORY=/repo/r -e RESTIC_PASSWORD=wrong \
        -e RESTIC_INIT_REPO=true "$IMAGE" echo CMD_REACHED
    expect_rc 1 || return 1
    expect_out "(restic exit ${RESTIC_EXIT_WRONG_PASSWORD})"
}

test_check_status() {
    capture run -e RESTIC_REPOSITORY=/tmp/repo --entrypoint sh "$IMAGE" -c 'restic init -q && /bin/check'
    expect_rc 0 || return 1
    expect_out "Check Successful" || return 1
    capture run -e RESTIC_REPOSITORY=/tmp/repo --entrypoint /bin/check "$IMAGE"
    expect_nonzero_rc || return 1
    expect_out "Check Failed with Status"
}

# Runs /bin/check against a `restic` stub that logs every call to /t/calls.
# Attempt N of `restic check` prints fixture $1 (then $2) and exits with $3
# (then $4); an empty fixture name prints nothing. CHECKS counts the attempts.
check_stub_run() {
    local out1=$1 out2=$2 rc1=$3 rc2=$4
    capture run -v "$FIXTURES:/fixtures:ro" -e RESTIC_REPOSITORY=/tmp/repo -e CHECK_RETRY_DELAY=0 \
        --entrypoint bash "$IMAGE" -c '
        mkdir -p /t/bin && : > /t/calls
        cat > /t/bin/restic <<EOF
#!/bin/sh
echo "\$*" >> /t/calls
[ "\$1" = check ] || exit 0
n=\$(grep -c ^check /t/calls)
if [ "\$n" -eq 1 ]; then out="'"$out1"'"; rc='"$rc1"'; else out="'"$out2"'"; rc='"$rc2"'; fi
[ -n "\$out" ] && cat "/fixtures/\$out"
exit "\$rc"
EOF
        chmod +x /t/bin/restic
        PATH=/t/bin:$PATH /bin/check; echo "RC=$?"
        echo "CHECKS=$(grep -c ^check /t/calls)"'
}

expect_no_out() {
    if grep -qF -- "$1" <<< "$out"; then
        echo "  unexpected output: $1"
        echo "$out" | sed 's/^/  | /'
        return 1
    fi
}

# A repository the backend would not open is retried; the retry's success is
# the result, so nothing reports a failure.
test_check_open_failure_retried() {
    check_stub_run check-open-failed.log "" 1 0
    expect_out "RC=0" || return 1
    expect_out "CHECKS=2" || return 1
    expect_out "Check Transport Error with Status 1" || return 1
    expect_out "Check Successful" || return 1
    expect_no_out "Check Failed"
}

# The 2026-12-12 run: downloads broke off, every pack read back on restic's own
# second attempt, and restic still called the repository damaged.
test_check_recovered_reads_retried() {
    check_stub_run check-reads-recovered.log "" 1 0
    expect_out "RC=0" || return 1
    expect_out "CHECKS=2" || return 1
    expect_out "Check Transport Error with Status 1" || return 1
    expect_no_out "Check Failed"
}

# A backend that stays down fails the run after the one retry.
test_check_transport_twice_fails() {
    check_stub_run check-open-failed.log check-open-failed.log 1 1
    expect_out "RC=1" || return 1
    expect_out "CHECKS=2" || return 1
    expect_out "Check Transport Error with Status 1" || return 1
    expect_out "Check Failed with Status 1"
}

# A pack that did not read back on the second attempt is damage: no retry.
test_check_unrecovered_read_not_retried() {
    check_stub_run check-read-not-recovered.log "" 1 0
    expect_out "RC=1" || return 1
    expect_out "CHECKS=1" || return 1
    expect_out "Check Failed with Status 1" || return 1
    expect_no_out "Check Transport Error"
}

# Output the classifier has never seen is damage: no retry.
test_check_unknown_output_not_retried() {
    check_stub_run "" "" 1 0
    expect_out "RC=1" || return 1
    expect_out "CHECKS=1" || return 1
    expect_out "Check Failed with Status 1" || return 1
    expect_no_out "Check Transport Error"
}

# Real damage from real restic: a data pack overwritten on disk. A wrapper
# logs each `restic check` before running the real binary, so CHECKS=1 proves
# the check ran once and was not retried.
test_check_real_damage_not_retried() {
    capture run -e RESTIC_REPOSITORY=/tmp/repo -e RESTIC_DATA_SUBSET=100% -e CHECK_RETRY_DELAY=0 \
        --entrypoint bash "$IMAGE" -c '
        restic init -q && mkdir -p /data && head -c 100000 /dev/urandom > /data/f && /bin/backup > /dev/null
        pack=$(find /tmp/repo/data -type f | head -1)
        printf "corrupt" | dd of="$pack" bs=1 seek=100 conv=notrunc 2> /dev/null
        mkdir -p /t/bin && : > /t/calls
        printf "#!/bin/sh\necho \"\$*\" >> /t/calls\nexec /usr/bin/restic \"\$@\"\n" > /t/bin/restic
        chmod +x /t/bin/restic
        PATH=/t/bin:$PATH /bin/check; echo "RC=$?"
        echo "CHECKS=$(grep -c ^check /t/calls)"'
    expect_out "RC=1" || return 1
    expect_out "CHECKS=1" || return 1
    expect_out "Check Failed with Status 1" || return 1
    expect_no_out "Check Transport Error"
}

test_pre_check_failure() {
    mkdir -p "$WORK_DIR/hooks"
    printf '#!/bin/sh\nexit 1\n' > "$WORK_DIR/hooks/pre-check.sh"
    chmod 755 "$WORK_DIR/hooks" "$WORK_DIR/hooks/pre-check.sh"
    capture run -v "$WORK_DIR/hooks:/hooks:ro" -e RESTIC_REPOSITORY=/tmp/repo --entrypoint sh "$IMAGE" \
        -c 'restic init -q && /bin/check'
    expect_rc 1 || return 1
    expect_out "pre-check script failed"
}

test_backup_status() {
    capture run -e RESTIC_REPOSITORY=/tmp/repo --entrypoint sh "$IMAGE" -c 'restic init -q && /bin/backup'
    expect_rc 0 || return 1
    capture run -e RESTIC_REPOSITORY=/tmp/repo --entrypoint /bin/backup "$IMAGE"
    expect_nonzero_rc
}

# The entrypoint prints the crontab it wrote: the default must schedule the
# backup, an empty BACKUP_CRON must not, and CHECK_CRON must work either way.
test_backup_cron() {
    local crontab=(sed 's/^/CRON: /' /var/spool/cron/crontabs/root)
    capture run -e RESTIC_REPOSITORY=/tmp/repo -e RESTIC_INIT_REPO=true "$IMAGE" "${crontab[@]}"
    expect_out "CRON: 0 */6 * * * " || return 1
    capture run -e RESTIC_REPOSITORY=/tmp/repo -e RESTIC_INIT_REPO=true -e BACKUP_CRON= \
        -e "CHECK_CRON=0 12 9 * *" "$IMAGE" "${crontab[@]}"
    expect_out "BACKUP_CRON is empty, no backup cron job set up" || return 1
    expect_out "CRON: 0 12 9 * * " || return 1
    if grep -q '^CRON: .*/bin/backup' <<< "$out"; then
        echo "  an empty BACKUP_CRON still scheduled /bin/backup"
        return 1
    fi
}

# Runs the backup job exactly as cron would, under tini like the sidecars: its
# result lines must reach the container's stdout, where Loki reads them.
test_job_logs_to_stdout() {
    capture run --init -e RESTIC_REPOSITORY=/tmp/repo -e RESTIC_INIT_REPO=true "$IMAGE" \
        bash -c 'eval "$(grep /bin/backup /var/spool/cron/crontabs/root | cut -d" " -f6-)"'
    expect_rc 0 || return 1
    expect_out "Backup Successful" || return 1
    capture docker image inspect --format '{{json .Config.Cmd}}' "$IMAGE"
    expect_out '["crond","-f"]' || return 1
    capture run --entrypoint sh "$IMAGE" -c '[ -e /var/log/cron.log ] && echo PRESENT || echo ABSENT'
    expect_out ABSENT
}

# The summary line of each run, from /data with files a, b and c; the second
# run changes a, adds d and leaves b and c alone.
test_backup_summary() {
    capture run -e RESTIC_REPOSITORY=/tmp/repo --entrypoint sh "$IMAGE" -c '
        restic init -q && mkdir -p /data && for f in a b c; do echo $f > /data/$f; done
        /bin/backup && echo changed > /data/a && echo d > /data/d && /bin/backup'
    expect_rc 0 || return 1
    expect_out 'msg="Backup Summary" files_new=3 files_changed=0 files_unmodified=0 files_total=3 data_added=' || return 1
    expect_out 'msg="Backup Summary" files_new=1 files_changed=1 files_unmodified=2 files_total=4 data_added=' || return 1
    if ! grep -qE 'bytes_total=[0-9]+ snapshot=[0-9a-f]{8}$' <<< "$out"; then
        echo "  expected bytes_total and an 8-character snapshot id at the end of the line"
        echo "$out" | sed 's/^/  | /'
        return 1
    fi
}

# A file restic cannot read (root without the DAC capabilities) fails the run
# with exit status 3, but the snapshot exists and its summary is logged.
test_backup_summary_partial() {
    capture run -e RESTIC_REPOSITORY=/tmp/repo --cap-drop DAC_OVERRIDE --cap-drop DAC_READ_SEARCH \
        --entrypoint sh "$IMAGE" -c '
        restic init -q && mkdir -p /data && echo a > /data/a && echo b > /data/b && chmod 000 /data/b
        /bin/backup'
    expect_rc 3 || return 1
    expect_out "Backup Failed with Status 3" || return 1
    expect_out 'msg="Backup Summary" files_new=1 files_changed=0 files_unmodified=0 files_total=1'
}

# Without a repository restic writes no summary: "Backup Failed" is the
# positive sign the run got past restic, and no summary line may follow.
test_backup_summary_fatal() {
    capture run -e RESTIC_REPOSITORY=/tmp/repo --entrypoint /bin/backup "$IMAGE"
    expect_nonzero_rc || return 1
    expect_out "Backup Failed with Status" || return 1
    if grep -q "Backup Summary" <<< "$out"; then
        echo "  a summary line was logged for a run without a snapshot"
        echo "$out" | sed 's/^/  | /'
        return 1
    fi
}

# Healthy with crond running (also with an empty crontab), unhealthy without:
# exactly 1, so a missing /bin/healthcheck (127) does not count as unhealthy.
test_healthcheck() {
    capture run -e BACKUP_CRON= --entrypoint sh "$IMAGE" -c ': > /var/spool/cron/crontabs/root && crond && /bin/healthcheck'
    expect_rc 0 || return 1
    capture run --entrypoint /bin/healthcheck "$IMAGE"
    expect_rc 1
}

# Runs a shell script in the image with a scratch layout under /t: database
# /t/data/app.db, dump directory /t/dump with a previous good copy in it, and
# a `sqlite3` stub in /t/bin that logs its arguments to /t/calls and runs
# $STUB. The script stores the helper's exit status in $rc.
sqlite_run() {
    local stub=$1 script=$2
    capture run -e "STUB=$stub" --entrypoint bash "$IMAGE" -c '
        mkdir -p /t/data /t/dump /t/bin && : > /t/calls
        echo "previous good copy" > /t/dump/app.db
        printf "#!/bin/sh\necho \"\$*\" >> /t/calls\n%s\n" "$STUB" > /t/bin/sqlite3
        chmod +x /t/bin/sqlite3
        '"$script"
}

# Every failure must exit 1, name the cause, leave the previous copy alone and
# leave no .partial file behind.
expect_failed_loudly() {
    expect_out "RC=1" || return 1
    expect_out "$1" || return 1
    expect_out "COPY=previous good copy" || return 1
    expect_out "PARTIALS=0"
}

readonly SQLITE_REPORT='echo "RC=$rc"; echo "COPY=$(cat /t/dump/app.db)"
    echo "PARTIALS=$(ls /t/dump | grep -c partial)"; echo "CALLS=$(wc -l < /t/calls)"'

# Rows that live only in the -wal file (no checkpoint on close) must be in the
# copy: the reason for .backup over restic reading the files one by one.
test_sqlite_backup_copies_wal() {
    capture run --entrypoint bash "$IMAGE" -c '
        sqlite3 /tmp/app.db ".dbconfig no_ckpt_on_close on" "PRAGMA journal_mode=WAL;" \
            "CREATE TABLE t (n INTEGER);" \
            "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 50) INSERT INTO t SELECT n FROM c;" > /dev/null
        [ -s /tmp/app.db-wal ] && echo WAL_HAS_DATA
        /bin/sqlite-backup /tmp/app.db /tmp/dump
        echo "RC=$?"
        echo "ROWS=$(sqlite3 /tmp/dump/app.db "SELECT count(*) FROM t;")"
        ls /tmp/dump'
    expect_out WAL_HAS_DATA || return 1
    expect_out "RC=0" || return 1
    expect_out "ROWS=50" || return 1
    if grep -q partial <<< "$out"; then
        echo "  a .partial file was left behind"
        return 1
    fi
}

test_sqlite_backup_missing_database() {
    sqlite_run "" "/bin/sqlite-backup /t/data/app.db /t/dump; rc=\$?; $SQLITE_REPORT"
    expect_failed_loudly "database /t/data/app.db not found"
}

# The stub logs every call, so CALLS=0 is a recorded fact, not an absence of
# evidence; test_sqlite_backup_copy_fails shows the same stub does log.
test_sqlite_backup_require_shm() {
    sqlite_run "" ": > /t/data/app.db
        PATH=/t/bin:\$PATH /bin/sqlite-backup /t/data/app.db /t/dump --require-shm; rc=\$?
        [ -e /t/data/app.db-shm ] && echo SHM_CREATED; $SQLITE_REPORT"
    expect_failed_loudly "app.db-shm missing" || return 1
    expect_out "CALLS=0" || return 1
    if grep -q SHM_CREATED <<< "$out"; then
        echo "  the -shm file was created"
        return 1
    fi
}

test_sqlite_backup_copy_fails() {
    sqlite_run "exit 1" ": > /t/data/app.db
        PATH=/t/bin:\$PATH /bin/sqlite-backup /t/data/app.db /t/dump; rc=\$?; $SQLITE_REPORT"
    expect_failed_loudly "sqlite3 .backup of /t/data/app.db failed" || return 1
    expect_out "CALLS=1"
}

# The stub writes a .partial on .backup and reports corruption on the check.
test_sqlite_backup_integrity_fails() {
    local stub='case "$*" in *.backup*) : > /t/dump/app.db.partial ;; *) echo "row 3 missing from index" ;; esac'
    sqlite_run "$stub" ": > /t/data/app.db
        PATH=/t/bin:\$PATH /bin/sqlite-backup /t/data/app.db /t/dump; rc=\$?; $SQLITE_REPORT"
    expect_failed_loudly "integrity check of the copy failed: row 3 missing from index" || return 1
    expect_out "CALLS=2"
}

test_sqlite_backup_usage() {
    capture run --entrypoint /bin/sqlite-backup "$IMAGE" /t/data/app.db
    expect_rc 2 || return 1
    expect_out "usage: sqlite-backup" || return 1
    capture run --entrypoint /bin/sqlite-backup "$IMAGE" /t/data/app.db /t/dump --require-wal
    expect_rc 2
}

for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do
    if "$t"; then
        echo "PASS $t"
    else
        echo "FAIL $t"
        failed+=("$t")
    fi
done

if [[ ${#failed[@]} -gt 0 ]]; then
    echo "${#failed[@]} test(s) failed: ${failed[*]}"
    exit 1
fi
echo "All tests passed"
