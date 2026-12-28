#!/bin/bash
# Offline regression tests: only the local stub below is executed as carina.
set -euo pipefail

ACCEPTANCE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
readonly ACCEPTANCE_DIR
RUNNER="$ACCEPTANCE_DIR/oidc_subject/run.sh"
readonly RUNNER
RESET_HINT='If this run did not finish cleanly, reset the test repository with: RESET=1 ./acceptance-tests/oidc_subject/run.sh'
readonly RESET_HINT
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/carina-github-shell-tests.XXXXXX")
readonly TEST_ROOT
trap 'rm -rf -- "$TEST_ROOT"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Replace any inherited credential; the test suite uses only this dummy value.
export GITHUB_TOKEN=dummy-token-value-for-tests-1234
unset DRY_RUN RESET CARINA_ACC_OTHER_TOKEN STUB_FAIL_ON STUB_LEAK STUB_FILE_LEAK STUB_WAIT_FOR_APPLY STUB_NO_LOCK STUB_LOCK_TOKEN_ELSEWHERE
export CARINA_BIN="$TEST_ROOT/carina"
export CARINA_GITHUB_WASM="$TEST_ROOT/github.wasm"
: > "$CARINA_GITHUB_WASM"

cat > "$CARINA_BIN" <<'STUB'
#!/bin/bash
set -euo pipefail
: > "$STUB_DIR/called"
if IFS= read -r -t 1 _ 2>/dev/null; then echo data; else echo empty; fi >> "$STUB_DIR/stdin"
if [[ ${1:-} == --version ]]; then
    [[ ! ${GITHUB_TOKEN+x} ]] || exit 1
    printf '%s\n' 'carina 0.0.0-stub'
    exit 0
fi
cp ./main.crn "$STUB_DIR/rendered"
printf '%s\n' "$*" >> "$STUB_DIR/calls"
printf '%s\n' "${PWD##*/}" >> "$STUB_DIR/dirs"
token=absent
other=absent
if [[ ${GITHUB_TOKEN+x} ]]; then
    token=present
fi
if [[ ${CARINA_ACC_OTHER_TOKEN+x} ]]; then
    if [[ $CARINA_ACC_OTHER_TOKEN == dummy-token-value-for-tests-1234 ]]; then
        other=dummy
    else
        other=present
    fi
fi
printf 'token=%s other=%s\n' "$token" "$other" >> "$STUB_DIR/env"
if [[ ${STUB_FILE_LEAK:-0} == 1 && -n ${GITHUB_TOKEN:-} ]]; then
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

case ${1:-} in
    init)
        if [[ -z ${CARINA_ACCEPT_CREDENTIALS:-} ]]; then
            mkdir -p .carina/providers
            printf '%s\n' 'Error: provider source file://... requires explicit consent to read environment variables, but stdin is not a terminal' >&2
            exit 1
        fi
        ;;
    plan|apply|destroy)
        if [[ ! -f ./carina-providers.lock ]]; then
            printf '%s\n' 'Error: Run `carina init`.' >&2
            exit 1
        fi
        if grep -qF 'env("CARINA_ACC_OTHER_TOKEN")' ./main.crn; then
            if [[ ! ${CARINA_ACC_OTHER_TOKEN+x} ]]; then
                printf '%s\n' 'Error: provider github: secret attribute token reads environment variable CARINA_ACC_OTHER_TOKEN, which is not set' >&2
                exit 1
            fi
        elif [[ -z ${GITHUB_TOKEN:-} ]]; then
            printf '%s\n' 'Error: provider github: secret attribute token is required; set GITHUB_TOKEN, or write token = env("NAME") in the provider block' >&2
            exit 1
        fi
        ;;
esac

call_count=$(wc -l < "$STUB_DIR/calls")
if [[ $call_count -eq ${STUB_FAIL_ON:-0} ]]; then
    printf '%s\n' 'stub failure' >&2
    exit 1
fi
case ${1:-} in
    init|validate)
        if [[ $1 == init ]]; then
            if [[ ${STUB_NO_LOCK:-0} != 1 ]]; then
                cat > ./carina-providers.lock <<'LOCK'
version = 6
[provider.credentials]
consent = "explicit"
[provider.credentials.attributes]
LOCK
                if [[ ${STUB_LOCK_TOKEN_ELSEWHERE:-0} == 1 ]]; then
                    printf '%s\n' '[provider.egress]' >> ./carina-providers.lock
                fi
                printf '%s\n' 'token = ["GITHUB_TOKEN"]' >> ./carina-providers.lock
            fi
            mkdir -p .carina/providers
            printf '%s\n' "${CARINA_ACCEPT_CREDENTIALS-}" > "$STUB_DIR/init-credentials"
            if [[ ${CARINA_TRUST_LOCAL_PROVIDER+x} ]]; then
                printf 'set=%s\n' "$CARINA_TRUST_LOCAL_PROVIDER" > "$STUB_DIR/init-trust"
            else
                printf '%s\n' 'unset' > "$STUB_DIR/init-trust"
            fi
        else
            head -n 1 ./main.crn >> "$STUB_DIR/validated"
        fi
        exit 0
        ;;
    apply)
        cp ./main.crn "$STUB_DIR/applied"
        if [[ ${STUB_WAIT_FOR_APPLY:-0} == 1 ]]; then
            : > "$STUB_DIR/apply-started"
            wait_for_release apply-release
        fi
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

assert_matches() {
    if ! grep -qE -- "$2" "$1"; then
        printf 'Expected result row missing from %s\n' "$1" >&2
        return 1
    fi
}

assert_no_calls() {
    if [[ -e $STUB_DIR/called ]]; then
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
    DRY_RUN=1 run_acceptance env -u CARINA_ACCEPT_CREDENTIALS -u CARINA_TRUST_LOCAL_PROVIDER "$RUNNER"
    assert_status 0 || return 1
    assert_calls 'init validate validate validate validate validate apply plan init apply' || return 1
    if [[ $(<"$STUB_DIR/init-credentials") != "file://$CARINA_GITHUB_WASM" ]]; then
        printf '%s\n' 'Init did not receive credential-default consent for the provider source' >&2
        return 1
    fi
    if [[ $(<"$STUB_DIR/init-trust") != unset ]]; then
        printf '%s\n' 'Init received an unexpected local provider trust setting' >&2
        return 1
    fi
    if [[ $(wc -l < "$STUB_DIR/env") -ne 10 ]] || grep -qvFx 'token=absent other=absent' "$STUB_DIR/env"; then
        printf '%s\n' 'Dry-run passed a token to the stub' >&2
        return 1
    fi
    assert_contains "$STUB_DIR/stdout" 'PASS: dry-run init' || return 1
    assert_contains "$STUB_DIR/stdout" 'PASS: dry-run credential consent recorded' || return 1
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
    assert_contains "$STUB_DIR/result" 'result: PASS (passed 12, failed 0)' || return 1
    local label
    for label in 'step 6 apply without token refused' 'step 7 override variable unset refused' \
        'step 8 init without consent refused' 'step 8 apply after refused init' 'step 8 no provider lock written'; do
        assert_matches "$STUB_DIR/result" "^PASS[[:space:]]+${label}[[:space:]]" || return 1
    done
    if [[ $(tail -n 2 "$STUB_DIR/dirs") != $'no-consent\nno-consent' ]]; then
        printf '%s\n' 'Missing-consent checks did not run in their own directory' >&2
        return 1
    fi
}

case_existing_consent() {
    new_case || return 1
    local credentials="file://$STUB_DIR/existing.wasm" trust="$STUB_DIR/aws.wasm=aws"
    CARINA_ACCEPT_CREDENTIALS="$credentials" CARINA_TRUST_LOCAL_PROVIDER="$trust" DRY_RUN=1 run_acceptance "$RUNNER"
    assert_status 0 || return 1
    if [[ $(<"$STUB_DIR/init-credentials") != "$credentials,file://$CARINA_GITHUB_WASM" ]]; then
        printf '%s\n' 'Init did not receive the existing credential consent followed by the provider source' >&2
        return 1
    fi
    if [[ $(<"$STUB_DIR/init-trust") != "set=$trust" ]]; then
        printf '%s\n' 'The runner changed the existing local provider trust setting' >&2
        return 1
    fi
}

case_relative_carina_bin() (
    new_case || return 1
    cd -- "$TEST_ROOT" || return 1
    CARINA_BIN=./carina DRY_RUN=1 run_acceptance "$RUNNER"
    assert_status 0 || return 1
    assert_calls 'init validate validate validate validate validate apply plan init apply'
)

case_invalid_dry_run() {
    new_case || return 1
    DRY_RUN=true run_acceptance "$RUNNER"
    assert_status 1 || return 1
    assert_contains "$STUB_DIR/stderr" 'ERROR: DRY_RUN must be 0 or 1' || return 1
    assert_no_calls || return 1
    assert_token_absent "$STUB_DIR/stdout" "$STUB_DIR/stderr"
}

case_invalid_reset() {
    new_case || return 1
    RESET=true run_acceptance "$RUNNER"
    assert_status 1 || return 1
    assert_contains "$STUB_DIR/stderr" 'ERROR: RESET must be 0 or 1' || return 1
    assert_no_calls
}

case_conflicting_modes() {
    new_case || return 1
    DRY_RUN=1 RESET=1 run_acceptance "$RUNNER"
    assert_status 1 || return 1
    assert_contains "$STUB_DIR/stderr" 'ERROR: DRY_RUN=1 and RESET=1 cannot be used together' || return 1
    assert_no_calls
}

case_reset_missing_token() {
    new_case || return 1
    RESET=1 run_acceptance env -u GITHUB_TOKEN "$RUNNER"
    assert_failure || return 1
    assert_contains "$STUB_DIR/stderr" GITHUB_TOKEN || return 1
    assert_no_calls || return 1
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'mode: reset' || return 1
    assert_contains "$STUB_DIR/result" "$RESET_HINT"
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
    assert_calls 'init apply plan plan apply plan plan apply plan apply plan destroy plan apply plan plan plan apply plan destroy plan init apply' || return 1
    if [[ -e $STUB_DIR/applied ]]; then
        printf '%s\n' 'Destroy left applied state behind' >&2
        return 1
    fi
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'mode: real' || return 1
    assert_contains "$STUB_DIR/result" 'carina: carina 0.0.0-stub' || return 1
    assert_contains "$STUB_DIR/result" 'cleanup: not needed' || return 1
    assert_contains "$STUB_DIR/result" 'result: PASS (passed 25, failed 0)' || return 1
    if [[ $(grep -c '^PASS  ' "$STUB_DIR/result") != 25 ]]; then
        printf '%s\n' 'Expected 25 PASS rows in the result block' >&2
        return 1
    fi
    assert_token_absent "$STUB_DIR/calls" "$STUB_DIR/stdout" "$STUB_DIR/stderr"
}

case_carina_stdin_detached() {
    new_case || return 1
    RUN_STATUS=0
    "$RUNNER" <<< $'y\ny\ny' > "$STUB_DIR/stdout" 2> "$STUB_DIR/stderr" || RUN_STATUS=$?
    assert_status 0 || return 1
    if [[ ! -s $STUB_DIR/stdin ]] || grep -qvFx empty "$STUB_DIR/stdin"; then
        printf '%s\n' 'Carina did not receive empty stdin on every call' >&2
        return 1
    fi
}

case_override_env() {
    new_case || return 1
    CARINA_ACC_OTHER_TOKEN=inherited-must-be-cleared run_acceptance "$RUNNER"
    assert_status 0 || return 1
    local line expected index=0
    while IFS= read -r line; do
        index=$((index + 1))
        case $index in
            14|16|22|23) expected='token=absent other=absent' ;;
            18|19|20|21) expected='token=absent other=dummy' ;;
            *) expected='token=present other=absent' ;;
        esac
        if [[ $line != "$expected" ]]; then
            printf 'Unexpected credential environment on call %s\n' "$index" >&2
            return 1
        fi
    done < "$STUB_DIR/env"
    [[ $index == 23 ]]
}

case_token_not_in_argv() {
    new_case || return 1
    local shim_dir="$STUB_DIR/shims" name binary
    mkdir "$shim_dir" || return 1
    for name in env grep find sed tail cat cp mv mkdir rm mktemp git stty dirname head wc cmp awk tr cut sort ls date; do
        binary=$(command -v "$name") || continue
        cat > "$shim_dir/$name" <<'SHIM' || return 1
#!/bin/bash
args=$*
args=${args//$'\n'/ }
printf '%s %s\n' "${0##*/}" "$args" >> "$STUB_DIR/argv"
SHIM
        # An rm guard on PATH looks up the next rm on PATH; with the shims still listed it could call this one again.
        if [[ $name == rm ]]; then
            printf 'PATH=%q\n' "$PATH" >> "$shim_dir/$name" || return 1
        fi
        printf 'exec %q "$@"\n' "$binary" >> "$shim_dir/$name" || return 1
        chmod +x "$shim_dir/$name" || return 1
    done
    PATH="$shim_dir:$PATH" run_acceptance "$RUNNER"
    assert_status 0 || return 1
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'result: PASS (passed 25, failed 0)' || return 1
    if [[ ! -s $STUB_DIR/argv ]]; then
        printf '%s\n' 'Argument-recording shims were not exercised' >&2
        return 1
    fi
    assert_token_absent "$STUB_DIR/argv" "$STUB_DIR/calls"
}

case_missing_lock_consent() {
    new_case || return 1
    STUB_NO_LOCK=1 run_acceptance "$RUNNER"
    assert_failure || return 1
    assert_calls init || return 1
    assert_result_block || return 1
    assert_matches "$STUB_DIR/result" '^FAIL[[:space:]]+step 1 credential consent recorded[[:space:]]+credential consent not recorded$'
}

case_lock_token_elsewhere() {
    new_case || return 1
    STUB_LOCK_TOKEN_ELSEWHERE=1 run_acceptance "$RUNNER"
    assert_failure || return 1
    assert_calls init || return 1
    assert_result_block || return 1
    assert_matches "$STUB_DIR/result" '^FAIL[[:space:]]+step 1 credential consent recorded[[:space:]]+credential consent not recorded$'
}

case_message_mismatch() {
    new_case || return 1
    cp -R "$ACCEPTANCE_DIR" "$STUB_DIR/acceptance-tests" || return 1
    local runner="$STUB_DIR/acceptance-tests/oidc_subject/run.sh"
    sed "s/^MSG_NO_TOKEN=.*/MSG_NO_TOKEN='message never printed by the stub'/" "$runner" > "$STUB_DIR/changed.sh" || return 1
    mv "$STUB_DIR/changed.sh" "$runner" || return 1
    chmod +x "$runner" || return 1
    DRY_RUN=1 run_acceptance "$runner"
    assert_failure || return 1
    assert_result_block || return 1
    assert_matches "$STUB_DIR/result" '^FAIL[[:space:]]+step 6 apply without token refused[[:space:]]+expected 1  got 1; message missing$'
}

case_reset() {
    new_case || return 1
    RESET=1 run_acceptance "$RUNNER"
    assert_status 0 || return 1
    assert_calls 'init apply destroy plan' || return 1
    assert_contains "$STUB_DIR/rendered" 'prevent_destroy = false' || return 1
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'mode: reset' || return 1
    assert_matches "$STUB_DIR/result" '^PASS[[:space:]]+reset init[[:space:]]+expected 0  got 0$' || return 1
    assert_matches "$STUB_DIR/result" '^PASS[[:space:]]+reset customize[[:space:]]+expected 0  got 0$' || return 1
    assert_matches "$STUB_DIR/result" '^PASS[[:space:]]+reset destroy[[:space:]]+expected 0  got 0$' || return 1
    assert_matches "$STUB_DIR/result" '^PASS[[:space:]]+reset plan[[:space:]]+expected 2  got 2$' || return 1
    assert_contains "$STUB_DIR/result" 'cleanup: not needed' || return 1
    assert_contains "$STUB_DIR/result" 'result: PASS (passed 4, failed 0)' || return 1
    assert_token_absent "$STUB_DIR/calls" "$STUB_DIR/stdout" "$STUB_DIR/stderr"
}

case_reset_destroy_failure() {
    new_case || return 1
    RESET=1 STUB_FAIL_ON=3 run_acceptance "$RUNNER"
    assert_failure || return 1
    assert_calls 'init apply destroy destroy' || return 1
    assert_result_block || return 1
    assert_matches "$STUB_DIR/result" '^FAIL[[:space:]]+reset destroy[[:space:]]+expected 0  got 1$' || return 1
    assert_matches "$STUB_DIR/result" '^PASS[[:space:]]+cleanup destroy[[:space:]]+expected 0  got 0$' || return 1
    assert_contains "$STUB_DIR/result" 'mode: reset' || return 1
    assert_contains "$STUB_DIR/result" 'cleanup: destroy succeeded' || return 1
    assert_contains "$STUB_DIR/result" "$RESET_HINT"
}

case_step_2_failure() {
    new_case || return 1
    STUB_FAIL_ON=5 run_acceptance "$RUNNER"
    assert_failure || return 1
    assert_calls 'init apply plan plan apply destroy' || return 1
    assert_contains "$STUB_DIR/stderr" 'Cleaning up' || return 1
    assert_result_block || return 1
    assert_contains "$STUB_DIR/result" 'cleanup destroy' || return 1
    assert_contains "$STUB_DIR/result" 'cleanup: destroy succeeded' || return 1
    assert_contains "$STUB_DIR/result" 'result: FAIL (passed 6, failed 1)' || return 1
    assert_contains "$STUB_DIR/result" "$RESET_HINT"
}

case_interrupted_apply() {
    new_case || return 1
    local runner_pid marker_status=0
    STUB_WAIT_FOR_APPLY=1 "$RUNNER" < /dev/null > "$STUB_DIR/stdout" 2> "$STUB_DIR/stderr" &
    runner_pid=$!
    if wait_for_marker "$STUB_DIR/apply-started"; then
        kill -TERM "$runner_pid" || marker_status=1
    else
        marker_status=1
        kill -TERM "$runner_pid" 2>/dev/null || :
    fi
    : > "$STUB_DIR/apply-release"
    wait_for_runner "$runner_pid" || marker_status=1
    RUN_STATUS=0
    wait "$runner_pid" || RUN_STATUS=$?
    [[ $marker_status == 0 ]] || return 1
    assert_failure || return 1
    assert_result_block || return 1
    assert_matches "$STUB_DIR/result" '^FAIL[[:space:]]+step 1 create[[:space:]]+interrupted' || return 1
    assert_contains "$STUB_DIR/result" "$RESET_HINT"
}

case_apply_after_destroy() {
    new_case || return 1
    cp -R "$ACCEPTANCE_DIR" "$STUB_DIR/acceptance-tests" || return 1
    cat >> "$STUB_DIR/acceptance-tests/oidc_subject/run.sh" <<'STEP' || return 1

render_step step4.crn || exit 1
expect_exit 0 'after step 8 reapply' apply --auto-approve || exit 1
STEP
    run_acceptance "$STUB_DIR/acceptance-tests/oidc_subject/run.sh"
    assert_status 0 || return 1
    assert_calls 'init apply plan plan apply plan plan apply plan apply plan destroy plan apply plan plan plan apply plan destroy plan init apply apply destroy' || return 1
    if [[ -e $STUB_DIR/applied ]]; then
        printf '%s\n' 'Apply after step 8 was not cleaned up' >&2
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
run_case 'dry-run removes credentials, validates every fixture and checks refusals' case_dry_run
run_case 'credential consent appends and existing local provider trust is preserved' case_existing_consent
run_case 'dry-run accepts a relative CARINA_BIN' case_relative_carina_bin
run_case 'invalid DRY_RUN refuses to run' case_invalid_dry_run
run_case 'invalid RESET refuses to run' case_invalid_reset
run_case 'DRY_RUN and RESET together refuse to run' case_conflicting_modes
run_case 'reset without a token refuses to run' case_reset_missing_token
run_case 'fixture source contains the exact WASM URL' case_rendered_source
run_case 'fixture source preserves ampersands in the WASM path' case_rendered_source ampersand
run_case 'fixture without a provider placeholder refuses to run' case_provider_placeholder_count 0
run_case 'fixture with multiple provider placeholders refuses to run' case_provider_placeholder_count 2
run_case 'real mode completes the lifecycle using the stub' case_real_run
run_case 'carina children receive empty stdin even when the runner has input' case_carina_stdin_detached
run_case 'override calls isolate credentials and never fall back to GITHUB_TOKEN' case_override_env
run_case 'token never appears in child process arguments' case_token_not_in_argv
run_case 'missing lock consent fails the run' case_missing_lock_consent
run_case 'lock token outside credential attributes fails the run' case_lock_token_elsewhere
run_case 'refusal with the wrong message fails the run' case_message_mismatch
run_case 'reset restores the default subject using the stub' case_reset
run_case 'reset destroy failure triggers best-effort cleanup' case_reset_destroy_failure
run_case 'step 2 failure triggers cleanup destroy' case_step_2_failure
run_case 'interrupted apply fails with an interrupted row and reset hint' case_interrupted_apply
run_case 'apply after step 8 triggers a new cleanup destroy' case_apply_after_destroy
run_case 'token leak fails without displaying the value' case_token_leak
run_case 'cleanup reports its own destroy exit code after an earlier token leak' case_cleanup_failure
run_case 'successful lifecycle scans every work file for the token' case_work_dir_token_leak 0
run_case 'failed lifecycle scans every work file for the token' case_work_dir_token_leak 1
run_case 'repository guard rejects another repository' case_repository_guard
run_case 'repository guard rejects an inline repository assignment' case_inline_repository_guard
run_case 'missing WASM refuses to run' case_missing_wasm

printf 'Passed: %s, Failed: %s\n' "$PASSED" "$FAILED"
[[ $FAILED == 0 ]]
