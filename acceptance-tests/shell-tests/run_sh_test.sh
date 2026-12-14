#!/bin/bash
# Offline regression tests: only the local stub below is executed as carina.
set -euo pipefail

ACCEPTANCE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
readonly ACCEPTANCE_DIR
RUNNER="$ACCEPTANCE_DIR/oidc_subject/run.sh"
readonly RUNNER
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/carina-github-shell-tests.XXXXXX")
readonly TEST_ROOT
trap 'rm -rf -- "$TEST_ROOT"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Replace any inherited credential; the test suite uses only this dummy value.
export GITHUB_TOKEN=dummy-token-value-for-tests-1234
unset DRY_RUN STUB_FAIL_ON STUB_LEAK STUB_FILE_LEAK STUB_WAIT_FOR_SIGNALS
export CARINA_BIN="$TEST_ROOT/carina"
export CARINA_GITHUB_WASM="$TEST_ROOT/github.wasm"
: > "$CARINA_GITHUB_WASM"

cat > "$CARINA_BIN" <<'STUB'
#!/bin/bash
set -euo pipefail
if [[ ${1:-} == --version ]]; then
    [[ ! ${GITHUB_TOKEN+x} ]] || exit 1
    printf '%s\n' 'carina 0.0.0-stub'
    exit 0
fi
cp ./main.crn "$STUB_DIR/rendered"
printf '%s\n' "$*" >> "$STUB_DIR/calls"
if [[ ${GITHUB_TOKEN+x} ]]; then
    printf '%s\n' 'token=present' >> "$STUB_DIR/env"
else
    printf '%s\n' 'token=absent' >> "$STUB_DIR/env"
fi
if [[ ${STUB_FILE_LEAK:-0} == 1 ]]; then
    mkdir -p .carina/cache
    printf '%s\n' "$GITHUB_TOKEN" > .carina/cache/provider-state
    cp .carina/cache/provider-state ./provider-state
fi

wait_for_release() {
    local attempt
    for ((attempt = 0; attempt < 100; attempt++)); do
        [[ -f $STUB_DIR/$1 ]] && return 0
        sleep 0.05
    done
    printf '%s\n' 'Timed out waiting for test release marker' >&2
    return 1
}

call_count=$(wc -l < "$STUB_DIR/calls")
if [[ $call_count -eq ${STUB_FAIL_ON:-0} ]]; then
    printf '%s\n' 'stub failure' >&2
    exit 1
fi
case ${1:-} in
    init|validate)
        if [[ $1 == validate ]]; then
            head -n 1 ./main.crn >> "$STUB_DIR/validated"
        fi
        exit 0
        ;;
    apply)
        cp ./main.crn "$STUB_DIR/applied"
        if [[ ${STUB_WAIT_FOR_SIGNALS:-0} == 1 ]]; then
            : > "$STUB_DIR/apply-started"
            wait_for_release apply-release
        fi
        ;;
    destroy)
        if [[ ${STUB_WAIT_FOR_SIGNALS:-0} == 1 ]]; then
            : > "$STUB_DIR/destroy-started"
            wait_for_release destroy-release
        fi
        rm -f -- "$STUB_DIR/applied"
        ;;
    plan)
        # Deliberate dummy-token leak to verify that the runner withholds logs.
        if [[ ${STUB_LEAK:-0} == 1 ]]; then
            printf '%s\n' "$GITHUB_TOKEN"
        fi
        if [[ ${2:-} == --detailed-exitcode && -f $STUB_DIR/applied ]] && cmp -s "$STUB_DIR/applied" ./main.crn; then
            exit 0
        fi
        exit 2
        ;;
    *)
        printf '%s\n' 'unexpected stub command' >&2
        exit 1
        ;;
esac
STUB
chmod +x "$CARINA_BIN"

PASSED=0
FAILED=0

new_case() {
    STUB_DIR=$(mktemp -d "$TEST_ROOT/case.XXXXXX") || return 1
    export STUB_DIR
    mkdir "$STUB_DIR/tmp" || return 1
    export TMPDIR="$STUB_DIR/tmp"
}

run_acceptance() {
    RUN_STATUS=0
    "$@" < /dev/null > "$STUB_DIR/stdout" 2> "$STUB_DIR/stderr" || RUN_STATUS=$?
}

assert_status() {
    if [[ $RUN_STATUS != "$1" ]]; then
        printf 'Expected exit %s, got %s\n' "$1" "$RUN_STATUS" >&2
        return 1
    fi
}

assert_failure() {
    if [[ $RUN_STATUS == 0 ]]; then
        printf '%s\n' 'Expected a nonzero exit status' >&2
        return 1
    fi
}

assert_contains() {
    if ! grep -qF -- "$2" "$1"; then
        printf 'Expected message missing from %s\n' "$1" >&2
        return 1
    fi
}

assert_matches() {
    if ! grep -qE -- "$2" "$1"; then
        printf 'Expected result row missing from %s\n' "$1" >&2
        return 1
    fi
}

assert_no_calls() {
    if [[ -e $STUB_DIR/calls ]]; then
        printf '%s\n' 'Stub was called unexpectedly' >&2
        return 1
    fi
}

assert_calls() {
    local actual='' command
    if [[ ! -f $STUB_DIR/calls ]]; then
        printf '%s\n' 'Missing stub call log' >&2
        return 1
    fi
    while IFS=' ' read -r command _; do
        actual="${actual:+$actual }$command"
    done < "$STUB_DIR/calls"
    if [[ $actual != "$1" ]]; then
        printf '%s\n' 'Unexpected stub call sequence' >&2
        return 1
    fi
}

assert_token_absent() {
    local file
    for file in "$@"; do
        if [[ -f $file ]] && grep -qF -f <(printf '%s\n' "$GITHUB_TOKEN") "$file"; then
            printf 'Dummy token escaped into %s\n' "$file" >&2
            return 1
        fi
    done
}

assert_result_block() {
    sed -n '/^===== carina-provider-github acceptance result (paste from here) =====$/,/^===== end of result =====$/p' \
        "$STUB_DIR/stdout" > "$STUB_DIR/result"
    assert_contains "$STUB_DIR/result" '===== carina-provider-github acceptance result (paste from here) =====' || return 1
    assert_contains "$STUB_DIR/result" '===== end of result ====='
}

wait_for_marker() {
    local marker=$1 attempt
    for ((attempt = 0; attempt < 100; attempt++)); do
        [[ -f $marker ]] && return 0
        sleep 0.05
    done
    printf 'Timed out waiting for %s\n' "${marker##*/}" >&2
    return 1
}

wait_for_runner() {
    local pid=$1 attempt
    for ((attempt = 0; attempt < 100; attempt++)); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.05
    done
    printf '%s\n' 'Timed out waiting for runner to exit' >&2
    kill -KILL "$pid" 2>/dev/null || :
    return 1
}

case_missing_token() {
    new_case || return 1
    run_acceptance env -u GITHUB_TOKEN "$RUNNER"
    assert_failure || return 1
    assert_contains "$STUB_DIR/stderr" GITHUB_TOKEN || return 1
    assert_contains "$STUB_DIR/stderr" 'or run it from a terminal to be prompted' || return 1
    assert_no_calls
}

case_dry_run() {
    new_case || return 1
    local fixture
    DRY_RUN=1 run_acceptance "$RUNNER"
    assert_status 0 || return 1
    assert_calls 'init validate validate validate validate' || return 1
    if [[ $(<"$STUB_DIR/env") != $'token=absent\ntoken=absent\ntoken=absent\ntoken=absent\ntoken=absent' ]]; then
        printf '%s\n' 'Dry-run passed a token to the stub' >&2
        return 1
    fi
    assert_contains "$STUB_DIR/stdout" 'PASS: dry-run init' || return 1
    for fixture in "$ACCEPTANCE_DIR"/oidc_subject/step*.crn; do
        head -n 1 "$fixture" >> "$STUB_DIR/expected-validations" || return 1
        fixture=${fixture##*/}
        assert_contains "$STUB_DIR/stdout" "PASS: dry-run validate ${fixture%.crn}" || return 1
    done
    if ! cmp -s "$STUB_DIR/expected-validations" "$STUB_DIR/validated"; then
        printf '%s\n' 'Dry-run did not validate every rendered fixture in order' >&2
        return 1
    fi
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'mode: dry-run' || return 1
    assert_contains "$STUB_DIR/result" 'result: PASS (passed 5, failed 0)'
}

case_invalid_dry_run() {
    new_case || return 1
    DRY_RUN=true run_acceptance "$RUNNER"
    assert_status 1 || return 1
    assert_contains "$STUB_DIR/stderr" 'ERROR: DRY_RUN must be 0 or 1' || return 1
    assert_no_calls || return 1
    assert_token_absent "$STUB_DIR/stdout" "$STUB_DIR/stderr"
}

case_rendered_source() {
    new_case || return 1
    local wasm=$CARINA_GITHUB_WASM
    if [[ ${1:-} == ampersand ]]; then
        wasm="$STUB_DIR/github&provider.wasm"
        : > "$wasm" || return 1
    fi
    CARINA_GITHUB_WASM="$wasm" DRY_RUN=1 run_acceptance "$RUNNER"
    assert_status 0 || return 1
    if [[ $(grep -cxF -- "  source = \"file://$wasm\"" "$STUB_DIR/rendered") != 1 ]]; then
        printf '%s\n' 'Rendered provider source does not match the WASM path exactly' >&2
        return 1
    fi
}

case_provider_placeholder_count() {
    new_case || return 1
    cp -R "$ACCEPTANCE_DIR" "$STUB_DIR/acceptance-tests" || return 1
    local fixture="$STUB_DIR/acceptance-tests/oidc_subject/step1.crn"
    if [[ $1 == 0 ]]; then
        sed 's/@PROVIDER_SOURCE@/github/' "$fixture" > "$STUB_DIR/changed.crn" || return 1
        mv "$STUB_DIR/changed.crn" "$fixture" || return 1
    else
        printf '\n# @PROVIDER_SOURCE@\n' >> "$fixture" || return 1
    fi
    DRY_RUN=1 run_acceptance "$STUB_DIR/acceptance-tests/oidc_subject/run.sh"
    assert_failure || return 1
    assert_contains "$STUB_DIR/stderr" 'must contain exactly one @PROVIDER_SOURCE@' || return 1
    assert_no_calls
}

case_real_run() {
    new_case || return 1
    run_acceptance "$RUNNER"
    assert_status 0 || return 1
    assert_calls 'init apply plan plan apply plan plan apply plan apply plan destroy plan' || return 1
    if [[ -e $STUB_DIR/applied ]]; then
        printf '%s\n' 'Destroy left applied state behind' >&2
        return 1
    fi
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'mode: real' || return 1
    assert_contains "$STUB_DIR/result" 'carina: carina 0.0.0-stub' || return 1
    assert_contains "$STUB_DIR/result" 'cleanup: not needed' || return 1
    assert_contains "$STUB_DIR/result" 'result: PASS (passed 13, failed 0)' || return 1
    if [[ $(grep -c '^PASS  ' "$STUB_DIR/result") != 13 ]]; then
        printf '%s\n' 'Expected 13 PASS rows in the result block' >&2
        return 1
    fi
    assert_token_absent "$STUB_DIR/calls" "$STUB_DIR/stdout" "$STUB_DIR/stderr"
}

case_step_2_failure() {
    new_case || return 1
    STUB_FAIL_ON=5 run_acceptance "$RUNNER"
    assert_failure || return 1
    assert_calls 'init apply plan plan apply destroy' || return 1
    assert_contains "$STUB_DIR/stderr" 'Cleaning up (Ctrl-C is ignored until cleanup ends)' || return 1
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'cleanup destroy' || return 1
    assert_contains "$STUB_DIR/result" 'cleanup: destroy succeeded' || return 1
    assert_contains "$STUB_DIR/result" 'result: FAIL (passed 5, failed 1)'
}

case_interrupted_apply() {
    new_case || return 1
    local signal=$1 exit_status=$2 runner_pid marker_status=0
    STUB_WAIT_FOR_SIGNALS=1 "$RUNNER" < /dev/null > "$STUB_DIR/stdout" 2> "$STUB_DIR/stderr" &
    runner_pid=$!
    if wait_for_marker "$STUB_DIR/apply-started"; then
        kill "-$signal" "$runner_pid" || marker_status=1
    else
        marker_status=1
        kill -TERM "$runner_pid" 2>/dev/null || :
    fi
    : > "$STUB_DIR/apply-release"
    if [[ $marker_status == 0 ]]; then
        if wait_for_marker "$STUB_DIR/destroy-started"; then
            # A second signal during cleanup must not interrupt the result block.
            kill "-$signal" "$runner_pid" || marker_status=1
        else
            marker_status=1
        fi
    fi
    : > "$STUB_DIR/destroy-release"
    wait_for_runner "$runner_pid" || marker_status=1
    RUN_STATUS=0
    wait "$runner_pid" || RUN_STATUS=$?
    [[ $marker_status == 0 ]] || return 1
    assert_status "$exit_status" || return 1
    assert_calls 'init apply destroy' || return 1
    assert_contains "$STUB_DIR/stderr" 'Cleaning up (Ctrl-C is ignored until cleanup ends)' || return 1
    assert_result_block || return 1
    assert_matches "$STUB_DIR/result" "^FAIL[[:space:]]+step 1 create[[:space:]]+interrupted \\(exit $exit_status\\)$" || return 1
    assert_contains "$STUB_DIR/result" 'cleanup: destroy succeeded' || return 1
    assert_contains "$STUB_DIR/result" 'result: FAIL' || return 1
    assert_token_absent "$STUB_DIR/calls" "$STUB_DIR/stdout" "$STUB_DIR/stderr" "$STUB_DIR/result"
}

case_dead_pipe() {
    new_case || return 1
    local controller_pid controller_status=0
    mkfifo "$STUB_DIR/output.fifo" || return 1
    (
        local reader_pid runner_pid='' signal_status=0
        cat "$STUB_DIR/output.fifo" > "$STUB_DIR/stdout" &
        reader_pid=$!
        wait_for_marker "$STUB_DIR/apply-started" || signal_status=1
        if [[ -f $STUB_DIR/runner.pid ]]; then
            runner_pid=$(<"$STUB_DIR/runner.pid")
        fi
        kill -KILL "$reader_pid" 2>/dev/null || signal_status=1
        wait "$reader_pid" 2>/dev/null || :
        if [[ -n $runner_pid ]]; then
            kill -INT "$runner_pid" || signal_status=1
        else
            signal_status=1
        fi
        : > "$STUB_DIR/apply-release"
        if [[ $signal_status == 0 ]]; then
            if wait_for_marker "$STUB_DIR/destroy-started"; then
                kill -PIPE "$runner_pid" || signal_status=1
                kill -HUP "$runner_pid" || signal_status=1
            else
                signal_status=1
            fi
        fi
        : > "$STUB_DIR/destroy-release"
        if [[ -n $runner_pid ]]; then
            wait_for_runner "$runner_pid" || signal_status=1
        fi
        exit "$signal_status"
    ) &
    controller_pid=$!
    RUN_STATUS=0
    # Keep the runner in the foreground so Bash does not make it inherit ignored
    # SIGINT. exec still invokes run.sh through its own shebang in both harnesses.
    STUB_WAIT_FOR_SIGNALS=1 /bin/bash -c '
        printf "%s\n" "$$" > "$STUB_DIR/runner.pid"
        exec "$1"
    ' _ "$RUNNER" < /dev/null > "$STUB_DIR/output.fifo" 2>&1 || RUN_STATUS=$?
    wait "$controller_pid" || controller_status=$?
    [[ $controller_status == 0 ]] || return 1
    assert_status 130 || return 1
    assert_calls 'init apply destroy' || return 1
    if [[ -e $STUB_DIR/applied ]]; then
        printf '%s\n' 'Dead-pipe cleanup left applied state behind' >&2
        return 1
    fi
    assert_token_absent "$STUB_DIR/calls" "$STUB_DIR/stdout"
}

case_apply_after_destroy() {
    new_case || return 1
    cp -R "$ACCEPTANCE_DIR" "$STUB_DIR/acceptance-tests" || return 1
    cat >> "$STUB_DIR/acceptance-tests/oidc_subject/run.sh" <<'STEP' || return 1

expect_exit 0 'step 6 reapply' apply --auto-approve || exit 1
STEP
    run_acceptance "$STUB_DIR/acceptance-tests/oidc_subject/run.sh"
    assert_status 0 || return 1
    assert_calls 'init apply plan plan apply plan plan apply plan apply plan destroy plan apply destroy' || return 1
    if [[ -e $STUB_DIR/applied ]]; then
        printf '%s\n' 'Apply after step 5 was not cleaned up' >&2
        return 1
    fi
    assert_result_block || return 1
    assert_matches "$STUB_DIR/result" '^PASS[[:space:]]+cleanup destroy[[:space:]]+expected 0  got 0$' || return 1
    assert_contains "$STUB_DIR/result" 'cleanup: destroy succeeded'
}

case_token_leak() {
    new_case || return 1
    STUB_LEAK=1 run_acceptance "$RUNNER"
    assert_failure || return 1
    assert_contains "$STUB_DIR/stderr" 'token value found' || return 1
    assert_contains "$STUB_DIR/stderr" 'Log withheld' || return 1
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'token value found in output' || return 1
    assert_matches "$STUB_DIR/result" '^PASS[[:space:]]+cleanup destroy[[:space:]]+expected 0  got 0$' || return 1
    assert_contains "$STUB_DIR/result" 'result: FAIL' || return 1
    assert_matches "$STUB_DIR/result" '^FAIL[[:space:]]+token scan[[:space:]]+carina\.log token value found$' || return 1
    assert_token_absent "$STUB_DIR/calls" "$STUB_DIR/stdout" "$STUB_DIR/stderr" "$STUB_DIR/result"
}

case_cleanup_failure() {
    new_case || return 1
    STUB_LEAK=1 STUB_FAIL_ON=4 run_acceptance "$RUNNER"
    assert_status 1 || return 1
    assert_calls 'init apply plan destroy' || return 1
    assert_result_block || return 1
    assert_matches "$STUB_DIR/result" '^FAIL[[:space:]]+cleanup destroy[[:space:]]+expected 0  got 1$' || return 1
    assert_contains "$STUB_DIR/result" 'cleanup: destroy FAILED' || return 1
    assert_contains "$STUB_DIR/stderr" '  stub failure' || return 1
    assert_token_absent "$STUB_DIR/calls" "$STUB_DIR/stdout" "$STUB_DIR/stderr" "$STUB_DIR/result"
}

case_work_dir_token_leak() {
    new_case || return 1
    STUB_FILE_LEAK=1 STUB_FAIL_ON=$1 run_acceptance "$RUNNER"
    assert_failure || return 1
    assert_result_block || return 1
    assert_matches "$STUB_DIR/result" '^FAIL[[:space:]]+token scan[[:space:]]+\.carina/cache/provider-state token value found$' || return 1
    assert_matches "$STUB_DIR/result" '^FAIL[[:space:]]+token scan[[:space:]]+provider-state token value found$' || return 1
    assert_contains "$STUB_DIR/result" 'result: FAIL' || return 1
    assert_token_absent "$STUB_DIR/calls" "$STUB_DIR/stdout" "$STUB_DIR/stderr" "$STUB_DIR/result"
}

case_repository_guard() {
    new_case || return 1
    cp -R "$ACCEPTANCE_DIR" "$STUB_DIR/acceptance-tests" || return 1
    local fixture="$STUB_DIR/acceptance-tests/oidc_subject/step2.crn"
    sed 's|"carina-test/oidc-subject"|"carina-rs/carina"|' "$fixture" > "$STUB_DIR/changed.crn" || return 1
    mv "$STUB_DIR/changed.crn" "$fixture" || return 1
    DRY_RUN=1 run_acceptance "$STUB_DIR/acceptance-tests/oidc_subject/run.sh"
    assert_failure || return 1
    assert_contains "$STUB_DIR/stderr" 'carina-test/oidc-subject' || return 1
    assert_no_calls
}

case_inline_repository_guard() {
    new_case || return 1
    cp -R "$ACCEPTANCE_DIR" "$STUB_DIR/acceptance-tests" || return 1
    printf '\ngithub.actions.OidcSubject { repository = "carina-rs/carina" }\n' >> \
        "$STUB_DIR/acceptance-tests/oidc_subject/step2.crn" || return 1
    DRY_RUN=1 run_acceptance "$STUB_DIR/acceptance-tests/oidc_subject/run.sh"
    assert_failure || return 1
    assert_contains "$STUB_DIR/stderr" 'carina-test/oidc-subject' || return 1
    assert_no_calls
}

case_missing_wasm() {
    new_case || return 1
    CARINA_GITHUB_WASM="$STUB_DIR/missing.wasm" DRY_RUN=1 run_acceptance "$RUNNER"
    assert_failure || return 1
    assert_contains "$STUB_DIR/stderr" CARINA_GITHUB_WASM || return 1
    assert_no_calls
}

run_case() {
    local label=$1
    shift
    if "$@"; then
        PASSED=$((PASSED + 1))
        printf 'PASS: %s\n' "$label"
    else
        FAILED=$((FAILED + 1))
        printf 'FAIL: %s\n' "$label" >&2
    fi
}

run_case 'missing token refuses to run' case_missing_token
run_case 'dry-run removes the token, initializes once and validates every fixture' case_dry_run
run_case 'invalid DRY_RUN refuses to run' case_invalid_dry_run
run_case 'fixture source contains the exact WASM URL' case_rendered_source
run_case 'fixture source preserves ampersands in the WASM path' case_rendered_source ampersand
run_case 'fixture without a provider placeholder refuses to run' case_provider_placeholder_count 0
run_case 'fixture with multiple provider placeholders refuses to run' case_provider_placeholder_count 2
run_case 'real mode completes the lifecycle using the stub' case_real_run
run_case 'step 2 failure triggers cleanup destroy' case_step_2_failure
run_case 'interrupted apply records the check and survives a second TERM during cleanup' case_interrupted_apply TERM 143
run_case 'hung-up apply records the check and survives a second HUP during cleanup' case_interrupted_apply HUP 129
run_case 'interrupted apply destroys after the FIFO reader dies' case_dead_pipe
run_case 'apply after step 5 triggers a new cleanup destroy' case_apply_after_destroy
run_case 'token leak fails without displaying the value' case_token_leak
run_case 'cleanup reports its own destroy exit code after an earlier token leak' case_cleanup_failure
run_case 'successful lifecycle scans every work file for the token' case_work_dir_token_leak 0
run_case 'failed lifecycle scans every work file for the token' case_work_dir_token_leak 1
run_case 'repository guard rejects another repository' case_repository_guard
run_case 'repository guard rejects an inline repository assignment' case_inline_repository_guard
run_case 'missing WASM refuses to run' case_missing_wasm

printf 'Passed: %s, Failed: %s\n' "$PASSED" "$FAILED"
[[ $FAILED == 0 ]]
