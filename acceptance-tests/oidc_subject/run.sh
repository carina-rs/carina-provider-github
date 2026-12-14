#!/bin/bash
# Exercise the OIDC subject lifecycle on the fixed carina-test/oidc-subject repository.
# Usage: ./run.sh (prompts for a token), DRY_RUN=1 ./run.sh, or RESET=1 ./run.sh
# CARINA_BIN selects carina; CARINA_GITHUB_WASM selects an already-built provider.
set -euo pipefail

case ${DRY_RUN:-} in
    ''|0|1) ;;
    *)
        printf '%s\n' 'ERROR: DRY_RUN must be 0 or 1' >&2
        exit 1
        ;;
esac

case ${RESET:-} in
    ''|0|1) ;;
    *)
        printf '%s\n' 'ERROR: RESET must be 0 or 1' >&2
        exit 1
        ;;
esac

if [[ ${DRY_RUN:-0} == 1 && ${RESET:-0} == 1 ]]; then
    printf '%s\n' 'ERROR: DRY_RUN=1 and RESET=1 cannot be used together' >&2
    exit 1
fi

readonly REPOSITORY="carina-test/oidc-subject"
SUITE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
readonly SUITE_DIR

guard_repository() {
    local fixture assignment value found
    for fixture in "$SUITE_DIR"/step*.crn; do
        found=0
        if [[ -f $fixture ]]; then
            while IFS= read -r assignment; do
                value=${assignment#*=}
                value=${value#"${value%%[![:space:]]*}"}
                if [[ $value != "\"$REPOSITORY\"" ]]; then
                    printf 'ERROR: %s names a repository other than %s; this suite only runs against that repository\n' "$fixture" "$REPOSITORY" >&2
                    return 1
                fi
                found=1
            done < <(grep -o 'repository[[:space:]]*=[[:space:]]*[^[:space:]}]*' "$fixture")
        fi
        if [[ $found == 0 ]]; then
            printf 'ERROR: %s names a repository other than %s; this suite only runs against that repository\n' "$fixture" "$REPOSITORY" >&2
            return 1
        fi
    done
}

guard_repository || exit 1
# shellcheck source=acceptance-tests/shared/_helpers.sh
source "$SUITE_DIR/../shared/_helpers.sh" || exit 1

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/carina-github-acc.XXXXXX")
readonly WORK_DIR
LOG="$WORK_DIR/carina.log"
readonly LOG
WORK_DIR_PREFIX="${TMPDIR:-/tmp}/carina-github-acc."
readonly WORK_DIR_PREFIX
PASSED=0
FAILED=0
RESULT_ROWS=()
NEEDS_CLEANUP=0
CURRENT_LABEL=''

carina_run() {
    local log=$1
    shift
    (
        cd "$WORK_DIR" || exit 1
        if [[ ${DRY_RUN:-0} == 1 ]]; then
            run_logged "$log" env -u GITHUB_TOKEN "$CARINA_BIN" "$@"
        else
            run_logged "$log" "$CARINA_BIN" "$@"
        fi
    )
}

render_step() {
    render_fixture "$SUITE_DIR/$1" "$WORK_DIR/main.crn" || return 1
    printf 'Rendered fixture: %s -> %s\n' "$SUITE_DIR/$1" "$WORK_DIR/main.crn" || :
}

record_result() {
    local result=$1 label=$2 details=$3 row
    printf -v row '%s  %-40s %s' "$result" "$label" "$details"
    RESULT_ROWS+=("$row")
    if [[ $result == PASS ]]; then
        PASSED=$((PASSED + 1))
    else
        FAILED=$((FAILED + 1))
    fi
}

expect_exit() {
    local expected=$1 label=$2 status=0
    shift 2
    if [[ ${1:-} == apply ]]; then
        NEEDS_CLEANUP=1
    fi
    CURRENT_LABEL=$label
    carina_run "$LOG" "$@" || status=$?
    if [[ ${1:-} == destroy && $status == 0 ]]; then
        NEEDS_CLEANUP=0
    fi
    CURRENT_LABEL=''
    if ! assert_no_token "$LOG"; then
        record_result FAIL "$label" 'token value found in output'
        printf 'FAIL: %s (token check failed)\n' "$label" >&2
        show_log "$LOG" || :
        return 1
    fi
    if [[ $status == "$expected" ]]; then
        record_result PASS "$label" "expected $expected  got $status"
        printf 'PASS: %s\n' "$label"
    else
        record_result FAIL "$label" "expected $expected  got $status"
        printf 'FAIL: %s (expected %s, got %s)\n' "$label" "$expected" "$status" >&2
        show_log "$LOG" || :
        return 1
    fi
}

interrupt() {
    local status=$1
    if [[ -n $CURRENT_LABEL ]]; then
        record_result FAIL "$CURRENT_LABEL" "interrupted (exit $status)"
        CURRENT_LABEL=''
    fi
    exit "$status"
}

remove_work_dir() {
    if [[ $WORK_DIR != "$WORK_DIR_PREFIX"* || $WORK_DIR == "$WORK_DIR_PREFIX" ]]; then
        printf '%s\n' 'ERROR: refusing to remove an unexpected work directory' >&2 || :
        return 1
    fi
    rm -rf -- "$WORK_DIR"
}

finish() {
    set +e
    local status=$1 cleanup_status=0 cleanup_token_status=0 cleanup='not needed'
    local mode=real result=PASS checkout carina_version file cleanup_log="$WORK_DIR/cleanup.log"
    trap - EXIT
    restore_token_tty
    if [[ $NEEDS_CLEANUP == 1 ]]; then
        printf '%s\n' 'Cleaning up' >&2 || :
        if render_step step4.crn; then
            carina_run "$cleanup_log" destroy --auto-approve || cleanup_status=$?
            assert_no_token "$cleanup_log" || cleanup_token_status=$?
        else
            cleanup_status=1
        fi
        if [[ $cleanup_token_status != 0 ]]; then
            record_result FAIL 'cleanup destroy' "expected 0  got $cleanup_status; token value found in output"
            status=1
        elif [[ $cleanup_status == 0 ]]; then
            record_result PASS 'cleanup destroy' "expected 0  got $cleanup_status"
        else
            record_result FAIL 'cleanup destroy' "expected 0  got $cleanup_status"
        fi
        if [[ $cleanup_status != 0 ]]; then
            cleanup="destroy FAILED (work dir kept: $WORK_DIR)"
            status=1
            show_log "$cleanup_log" || :
            printf 'Cleanup failed; work dir kept at %s\n' "$WORK_DIR" >&2 || :
        else
            NEEDS_CLEANUP=0
            cleanup='destroy succeeded'
        fi
    fi
    if [[ -n ${GITHUB_TOKEN:-} ]]; then
        while IFS= read -r -d '' file; do
            if ! assert_no_token "$file"; then
                record_result FAIL 'token scan' "${file#"$WORK_DIR/"} token value found"
                status=1
            fi
        done < <(find "$WORK_DIR" -type f -print0)
    fi
    if [[ $status != 0 && $FAILED == 0 ]]; then
        FAILED=1
    fi
    if [[ $FAILED != 0 ]]; then
        [[ $status != 0 ]] || status=1
    fi
    if [[ $status == 0 ]]; then
        if ! remove_work_dir; then
            FAILED=$((FAILED + 1))
            status=1
        fi
    fi
    if [[ $status != 0 ]]; then
        printf 'Work dir kept at %s\n' "$WORK_DIR" >&2 || :
        result=FAIL
    fi
    if [[ ${DRY_RUN:-0} == 1 ]]; then
        mode=dry-run
    elif [[ ${RESET:-0} == 1 ]]; then
        mode=reset
    fi
    checkout=$(git -C "$PROJECT_ROOT" rev-parse --short HEAD 2>/dev/null) || checkout=unknown
    carina_version=unknown
    # Early credential or fixture failures must not invoke carina, even for its version.
    if [[ ${RESULT_ROWS[0]+set} ]]; then
        carina_version=$(env -u GITHUB_TOKEN "$CARINA_BIN" --version 2>/dev/null) || carina_version=unknown
    fi
    carina_version=${carina_version%%$'\n'*}
    printf '%s\n' '===== carina-provider-github acceptance result (paste from here) =====' || :
    printf 'mode: %s\ncheckout: %s\ncarina: %s\n' "$mode" "$checkout" "${carina_version:-unknown}" || :
    if [[ ${RESULT_ROWS[0]+set} ]]; then
        printf '%s\n' "${RESULT_ROWS[@]}" || :
    fi
    printf 'cleanup: %s\n' "$cleanup" || :
    printf 'result: %s (passed %s, failed %s)\n' "$result" "$PASSED" "$FAILED" || :
    if [[ $result == FAIL && $mode != dry-run ]]; then
        printf '%s\n' 'If this run did not finish cleanly, reset the test repository with: RESET=1 ./acceptance-tests/oidc_subject/run.sh' || :
    fi
    printf '%s\n' '===== end of result =====' || :
    exit "$status"
}

trap 'finish "$?"' EXIT
trap 'interrupt 130' INT
trap 'interrupt 143' TERM
trap 'interrupt 129' HUP
trap 'interrupt 141' PIPE

if [[ ${DRY_RUN:-0} == 1 ]]; then
    # Discard an inherited credential before any helper could inspect it.
    unset GITHUB_TOKEN
    render_step step1.crn || exit 1
    expect_exit 0 'dry-run init' init || exit 1
    for fixture in "$SUITE_DIR"/step*.crn; do
        fixture=${fixture##*/}
        render_step "$fixture" || exit 1
        expect_exit 0 "dry-run validate ${fixture%.crn}" validate || exit 1
    done
    exit 0
fi

# This is the first credential read in a real or reset run.
require_token || exit 1

if [[ ${RESET:-0} == 1 ]]; then
    render_step step4.crn || exit 1
    expect_exit 0 'reset init' init || exit 1
    expect_exit 0 'reset customize' apply --auto-approve || exit 1
    expect_exit 0 'reset destroy' destroy --auto-approve || exit 1
    expect_exit 2 'reset plan' plan --detailed-exitcode || exit 1
    exit 0
fi

step_1() {
    render_step step1.crn || return 1
    expect_exit 0 'step 1 init' init || return 1
    expect_exit 0 'step 1 create' apply --auto-approve || return 1
    expect_exit 0 'step 1 no changes' plan --detailed-exitcode
}

step_2() {
    render_step step2.crn || return 1
    expect_exit 2 'step 2 update planned' plan --detailed-exitcode || return 1
    expect_exit 0 'step 2 update' apply --auto-approve || return 1
    expect_exit 0 'step 2 no changes' plan --detailed-exitcode
}

step_3() {
    render_step step3.crn || return 1
    expect_exit 2 'step 3 reset planned' plan --detailed-exitcode || return 1
    expect_exit 0 'step 3 reset to default' apply --auto-approve || return 1
    expect_exit 0 'step 3 no changes' plan --detailed-exitcode
}

step_4() {
    render_step step4.crn || return 1
    expect_exit 0 'step 4 customize with destruction allowed' apply --auto-approve || return 1
    expect_exit 0 'step 4 no changes' plan --detailed-exitcode
}

step_5() {
    expect_exit 0 'step 5 destroy' destroy --auto-approve || return 1
    expect_exit 2 'step 5 recreation planned' plan --detailed-exitcode
}

for step in step_1 step_2 step_3 step_4 step_5; do
    "$step" || exit 1
done
