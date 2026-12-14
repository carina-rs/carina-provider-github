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
unset DRY_RUN STUB_FAIL_ON STUB_LEAK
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
printf '%s\n' "$*" >> "$STUB_DIR/calls"
if [[ ${GITHUB_TOKEN+x} ]]; then
    printf '%s\n' 'token=present' >> "$STUB_DIR/env"
else
    printf '%s\n' 'token=absent' >> "$STUB_DIR/env"
fi
call_count=$(wc -l < "$STUB_DIR/calls")
if [[ $call_count -eq ${STUB_FAIL_ON:-0} ]]; then
    printf '%s\n' 'stub failure' >&2
    exit 1
fi
case ${1:-} in
    init|validate)
        exit 0
        ;;
    apply)
        cp ./main.crn "$STUB_DIR/applied"
        ;;
    destroy)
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

case_missing_token() {
    new_case || return 1
    run_acceptance env -u GITHUB_TOKEN bash "$RUNNER"
    assert_failure || return 1
    assert_contains "$STUB_DIR/stderr" GITHUB_TOKEN || return 1
    assert_contains "$STUB_DIR/stderr" 'or run it from a terminal to be prompted' || return 1
    assert_no_calls
}

case_dry_run() {
    new_case || return 1
    DRY_RUN=1 run_acceptance bash "$RUNNER"
    assert_status 0 || return 1
    assert_calls 'init validate' || return 1
    if [[ $(<"$STUB_DIR/env") != $'token=absent\ntoken=absent' ]]; then
        printf '%s\n' 'Dry-run passed a token to the stub' >&2
        return 1
    fi
    assert_contains "$STUB_DIR/stdout" 'PASS: dry-run init' || return 1
    assert_contains "$STUB_DIR/stdout" 'PASS: dry-run validate' || return 1
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'mode: dry-run' || return 1
    assert_contains "$STUB_DIR/result" 'result: PASS (passed 2, failed 0)'
}

case_real_run() {
    new_case || return 1
    run_acceptance bash "$RUNNER"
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
    STUB_FAIL_ON=5 run_acceptance bash "$RUNNER"
    assert_failure || return 1
    assert_calls 'init apply plan plan apply destroy' || return 1
    assert_contains "$STUB_DIR/stderr" 'Cleaning up:' || return 1
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'cleanup destroy' || return 1
    assert_contains "$STUB_DIR/result" 'cleanup: destroy succeeded' || return 1
    assert_contains "$STUB_DIR/result" 'result: FAIL (passed 5, failed 1)'
}

case_token_leak() {
    new_case || return 1
    STUB_LEAK=1 run_acceptance bash "$RUNNER"
    assert_failure || return 1
    assert_contains "$STUB_DIR/stderr" 'token value found' || return 1
    assert_contains "$STUB_DIR/stderr" 'Log withheld' || return 1
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'token value found in output' || return 1
    assert_contains "$STUB_DIR/result" 'result: FAIL' || return 1
    assert_token_absent "$STUB_DIR/calls" "$STUB_DIR/stdout" "$STUB_DIR/stderr" "$STUB_DIR/result"
}

case_repository_guard() {
    new_case || return 1
    cp -R "$ACCEPTANCE_DIR" "$STUB_DIR/acceptance-tests" || return 1
    local fixture="$STUB_DIR/acceptance-tests/oidc_subject/step2.crn"
    sed 's|"carina-test/oidc-subject"|"carina-rs/carina"|' "$fixture" > "$STUB_DIR/changed.crn" || return 1
    mv "$STUB_DIR/changed.crn" "$fixture" || return 1
    DRY_RUN=1 run_acceptance bash "$STUB_DIR/acceptance-tests/oidc_subject/run.sh"
    assert_failure || return 1
    assert_contains "$STUB_DIR/stderr" 'carina-test/oidc-subject' || return 1
    assert_no_calls
}

case_missing_wasm() {
    new_case || return 1
    CARINA_GITHUB_WASM="$STUB_DIR/missing.wasm" DRY_RUN=1 run_acceptance bash "$RUNNER"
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
run_case 'dry-run removes the token and only initializes and validates' case_dry_run
run_case 'real mode completes the lifecycle using the stub' case_real_run
run_case 'step 2 failure triggers cleanup destroy' case_step_2_failure
run_case 'token leak fails without displaying the value' case_token_leak
run_case 'repository guard rejects another repository' case_repository_guard
run_case 'missing WASM refuses to run' case_missing_wasm

printf 'Passed: %s, Failed: %s\n' "$PASSED" "$FAILED"
[[ $FAILED == 0 ]]
