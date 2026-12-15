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

unset CARINA_ACC_OTHER_TOKEN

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
RUN_AS=default
RUN_DIR=$WORK_DIR
MSG_NO_TOKEN='secret attribute token is required'
MSG_OTHER_UNSET='reads environment variable CARINA_ACC_OTHER_TOKEN, which is not set'
MSG_NO_CONSENT='requires explicit consent to read environment variables'
MSG_RUN_INIT="Run \`carina init\`"
readonly MSG_NO_TOKEN MSG_OTHER_UNSET MSG_NO_CONSENT MSG_RUN_INIT

carina_run() {
    local log=$1
    shift
    (
        cd "${RUN_DIR:-$WORK_DIR}" || exit 1
        if [[ ${DRY_RUN:-0} == 1 ]]; then
            unset GITHUB_TOKEN
        fi
        case $RUN_AS in
            default) ;;
            no-token) unset GITHUB_TOKEN ;;
            no-consent) unset GITHUB_TOKEN CARINA_ACCEPT_CREDENTIALS ;;
            other-only)
                export CARINA_ACC_OTHER_TOKEN="$GITHUB_TOKEN"
                unset GITHUB_TOKEN
                ;;
        esac
        # Detach stdin so carina never prompts for credential consent interactively.
        run_logged "$log" "$CARINA_BIN" "$@" </dev/null
    )
}

render_step() {
    local dir=${2:-$WORK_DIR}
    render_fixture "$SUITE_DIR/$1" "$dir/main.crn" || return 1
    printf 'Rendered fixture: %s -> %s\n' "$SUITE_DIR/$1" "$dir/main.crn" || :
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
    local expected=$1 label=$2 status=0 message='' message_missing=0 details
    local last_log="$WORK_DIR/last.log"
    shift 2
    if [[ ${1:-} == --message ]]; then
        message=$2
        shift 2
    fi
    if [[ ${1:-} == -- ]]; then
        shift
    fi
    if [[ ${1:-} == apply && ( $RUN_AS == default || $RUN_AS == other-only ) ]]; then
        NEEDS_CLEANUP=1
    fi
    : > "$last_log" || return 1
    CURRENT_LABEL=$label
    carina_run "$last_log" "$@" || status=$?
    if [[ ${1:-} == destroy && $status == 0 ]]; then
        NEEDS_CLEANUP=0
    fi
    CURRENT_LABEL=''
    cat "$last_log" >> "$LOG" || return 1
    if ! assert_no_token "$LOG"; then
        record_result FAIL "$label" 'token value found in output'
        printf 'FAIL: %s (token check failed)\n' "$label" >&2
        show_log "$LOG" || :
        return 1
    fi
    details="expected $expected  got $status"
    if [[ -n $message ]] && ! grep -qF -- "$message" "$last_log"; then
        message_missing=1
        details="$details; message missing"
    fi
    if [[ $status == "$expected" && $message_missing == 0 ]]; then
        record_result PASS "$label" "$details"
        printf 'PASS: %s\n' "$label"
    else
        record_result FAIL "$label" "$details"
        printf 'FAIL: %s (%s)\n' "$label" "$details" >&2
        show_log "$last_log" || :
        return 1
    fi
}

expect_lock_consent() {
    local label=$1 dir=${2:-$WORK_DIR}
    if [[ -f $dir/carina-providers.lock ]] && awk '
        /^\[/ {
            credentials = ($0 == "[provider.credentials]")
            attributes = ($0 == "[provider.credentials.attributes]")
        }
        credentials && $0 == "consent = \"explicit\"" { consent = 1 }
        attributes && $0 == "token = [\"GITHUB_TOKEN\"]" { token = 1 }
        END { exit !(consent && token) }
    ' "$dir/carina-providers.lock"; then
        record_result PASS "$label" 'credential consent recorded'
        printf 'PASS: %s\n' "$label"
    else
        record_result FAIL "$label" 'credential consent not recorded'
        printf 'FAIL: %s (credential consent not recorded)\n' "$label" >&2
        return 1
    fi
}

expect_no_lock() {
    local label=$1 dir=$2
    if [[ ! -e $dir/carina-providers.lock ]]; then
        record_result PASS "$label" 'no provider lock written'
        printf 'PASS: %s\n' "$label"
    else
        record_result FAIL "$label" 'provider lock written'
        printf 'FAIL: %s (provider lock written)\n' "$label" >&2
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
            RUN_AS=default RUN_DIR="$WORK_DIR" carina_run "$cleanup_log" destroy --auto-approve || cleanup_status=$?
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
        carina_version=$(env -u GITHUB_TOKEN "$CARINA_BIN" --version </dev/null 2>/dev/null) || carina_version=unknown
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

step_6_refusal() {
    render_step step4.crn || return 1
    RUN_AS=no-token expect_exit 1 'step 6 apply without token refused' --message "$MSG_NO_TOKEN" -- apply --auto-approve
}

step_7_unset() {
    render_step step7.crn || return 1
    RUN_AS=no-token expect_exit 1 'step 7 override variable unset refused' --message "$MSG_OTHER_UNSET" -- plan --detailed-exitcode
}

step_8() {
    local dir="$WORK_DIR/no-consent"
    mkdir -p "$dir" || return 1
    render_step step4.crn "$dir" || return 1
    RUN_AS=no-consent RUN_DIR="$dir" expect_exit 1 'step 8 init without consent refused' --message "$MSG_NO_CONSENT" -- init || return 1
    RUN_AS=no-token RUN_DIR="$dir" expect_exit 1 'step 8 apply after refused init' --message "$MSG_RUN_INIT" -- apply --auto-approve || return 1
    expect_no_lock 'step 8 no provider lock written' "$dir"
}

if [[ ${DRY_RUN:-0} == 1 ]]; then
    # Discard an inherited credential before any helper could inspect it.
    unset GITHUB_TOKEN
    render_step step1.crn || exit 1
    expect_exit 0 'dry-run init' init || exit 1
    expect_lock_consent 'dry-run credential consent recorded' || exit 1
    for fixture in "$SUITE_DIR"/step*.crn; do
        fixture=${fixture##*/}
        render_step "$fixture" || exit 1
        expect_exit 0 "dry-run validate ${fixture%.crn}" validate || exit 1
    done
    step_6_refusal || exit 1
    step_7_unset || exit 1
    step_8 || exit 1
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
    expect_lock_consent 'step 1 credential consent recorded' || return 1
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

step_6() {
    step_6_refusal || return 1
    expect_exit 2 'step 6 nothing created' plan --detailed-exitcode
}

step_7() {
    step_7_unset || return 1
    expect_exit 1 'step 7 no fallback to GITHUB_TOKEN' --message "$MSG_OTHER_UNSET" -- plan --detailed-exitcode || return 1
    RUN_AS=other-only expect_exit 0 'step 7 create via override' apply --auto-approve || return 1
    RUN_AS=other-only expect_exit 0 'step 7 no changes via override' plan --detailed-exitcode || return 1
    RUN_AS=other-only expect_exit 0 'step 7 destroy via override' destroy --auto-approve || return 1
    RUN_AS=other-only expect_exit 2 'step 7 recreation planned via override' plan --detailed-exitcode
}

for step in step_1 step_2 step_3 step_4 step_5 step_6 step_7 step_8; do
    "$step" || exit 1
done
