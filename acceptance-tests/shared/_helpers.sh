#!/bin/bash
# Sourced by acceptance runners; do not read credentials while loading this file.

PROJECT_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd) || return 1

if [[ -z ${CARINA_BIN:-} ]]; then
    CARINA_BIN=$(command -v carina) || {
        printf '%s\n' 'ERROR: carina binary not found; set CARINA_BIN' >&2
        return 1
    }
fi

if [[ $CARINA_BIN != */* ]]; then
    CARINA_BIN=$(command -v "$CARINA_BIN") || CARINA_BIN=''
fi
if [[ -n $CARINA_BIN && $CARINA_BIN != /* ]]; then
    CARINA_BIN="$PWD/$CARINA_BIN"
fi
if [[ ! -f $CARINA_BIN || ! -x $CARINA_BIN ]]; then
    printf '%s\n' 'ERROR: CARINA_BIN is not an executable file' >&2
    return 1
fi

GITHUB_WASM=${CARINA_GITHUB_WASM-"$PROJECT_ROOT/target/wasm32-wasip2/release/carina-provider-github.wasm"}
if [[ $GITHUB_WASM != /* || ! -f $GITHUB_WASM || $GITHUB_WASM == *:* || $GITHUB_WASM == *,* ]]; then
    printf '%s\n' \
        'ERROR: GitHub WASM must be an absolute path to an existing file, without colons or commas.' \
        'Build with cargo build -p carina-provider-github --target wasm32-wasip2 --release or set CARINA_GITHUB_WASM.' >&2
    return 1
fi

# carina init reads these comma-separated source lists for egress and credential
# consent, recording only the variable names of declared credential defaults.
export CARINA_ACCEPT_EGRESS="${CARINA_ACCEPT_EGRESS:+$CARINA_ACCEPT_EGRESS,}file://$GITHUB_WASM"
export CARINA_ACCEPT_CREDENTIALS="${CARINA_ACCEPT_CREDENTIALS:+$CARINA_ACCEPT_CREDENTIALS,}file://$GITHUB_WASM"

TOKEN_TTY_STATE=''

restore_token_tty() {
    if [[ -n $TOKEN_TTY_STATE ]]; then
        stty "$TOKEN_TTY_STATE" </dev/tty 2>/dev/null || :
        TOKEN_TTY_STATE=''
    fi
}

require_token() {
    if [[ -n ${GITHUB_TOKEN:-} ]]; then
        return 0
    fi
    local error='ERROR: GITHUB_TOKEN is not set. Export a fine-grained token limited to carina-test/oidc-subject with Actions read and write (see acceptance-tests/README.md). Use DRY_RUN=1 to run without a token.'
    if [[ -t 0 ]]; then
        TOKEN_TTY_STATE=$(stty -g </dev/tty 2>/dev/null) || TOKEN_TTY_STATE=''
        IFS= read -rs -p 'GitHub token for carina-test/oidc-subject (input hidden): ' GITHUB_TOKEN || :
        restore_token_tty
        printf '\n' >&2 || :
        if [[ -n ${GITHUB_TOKEN:-} ]]; then
            export GITHUB_TOKEN
            return 0
        fi
    else
        error="${error%.}, or run it from a terminal to be prompted."
    fi
    printf '%s\n' "$error" >&2
    return 1
}

render_fixture() {
    local src=$1 dest=$2 contents
    contents=$(<"$src") || return 1
    if [[ $contents != *@PROVIDER_SOURCE@* || ${contents#*@PROVIDER_SOURCE@} == *@PROVIDER_SOURCE@* ]]; then
        printf 'ERROR: %s must contain exactly one @PROVIDER_SOURCE@\n' "$src" >&2 || :
        return 1
    fi
    printf '%s\n' "${contents%%@PROVIDER_SOURCE@*}file://$GITHUB_WASM${contents#*@PROVIDER_SOURCE@}" > "$dest"
}

assert_no_token() {
    [[ -n ${GITHUB_TOKEN:-} ]] || return 0
    local file
    for file in "$@"; do
        [[ -f $file ]] || continue
        if grep -qF -f <(printf '%s\n' "$GITHUB_TOKEN") "$file"; then
            printf 'FAIL: token value found in %s\n' "$file" >&2 || :
            return 1
        fi
    done
}

run_logged() {
    local log=$1 status=0
    shift
    "$@" >>"$log" 2>&1 || status=$?
    return "$status"
}

show_log() {
    local log=$1
    if ! assert_no_token "$log"; then
        printf '%s\n' 'Log withheld because it contains the token value.' >&2 || :
        return 1
    fi
    if [[ -f $log ]]; then
        tail -n 40 "$log" | sed 's/^/  /' >&2 || :
    fi
}
