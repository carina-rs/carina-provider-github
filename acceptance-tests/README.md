# GitHub acceptance tests

The [OIDC subject runner](oidc_subject/run.sh) targets only `carina-test/oidc-subject`.
It refuses fixtures naming another repository; there is no repository override.
Steps 1-8 passed against GitHub on 2026-12-15 (checkout d0f8efb, carina 0.19.0 ea90f54; steps 1-5 also on f801df9); `RESET=1` remains unmeasured. The offline shell tests verify the runner with a stub.

## Running against GitHub (maintainer, in your own terminal)

Create a token: GitHub → Settings → Developer settings → Fine-grained tokens →
Generate new token. Set **Resource owner: carina-test**, **Repository access:
Only select repositories → carina-test/oidc-subject**, and **Repository permissions →
Actions: Read and write**. Metadata: read-only is added automatically. Use a short
expiry; revoke the token after the run if you like.

From the repository root, build the provider and install the CLI with `--rev` set
to the carina revision pinned in [Cargo.toml](../Cargo.toml), or point `CARINA_BIN` at an existing build:

```bash
cargo build -p carina-provider-github --target wasm32-wasip2 --release
cargo install --locked --git https://github.com/carina-rs/carina --rev "$(sed -n 's/^carina-plugin-sdk = .*rev = "\([0-9a-f]*\)".*/\1/p' Cargo.toml)" carina-cli
```

Run this one line. The token is prompted for with hidden input, never on the command
line or in shell history. An already exported `GITHUB_TOKEN` is used without a prompt.

```bash
./acceptance-tests/oidc_subject/run.sh
```

To reset the test repository to GitHub's default subject:

```bash
RESET=1 ./acceptance-tests/oidc_subject/run.sh
```

The defaults are `carina` on `PATH` and
`target/wasm32-wasip2/release/carina-provider-github.wasm`. To override them, prefix
the run with `CARINA_BIN=/path/to/carina CARINA_GITHUB_WASM=/abs/path/to/carina-provider-github.wasm`.
The WASM path must exist and contain neither `:` nor `,`. The runner appends to
`CARINA_ACCEPT_EGRESS` and `CARINA_ACCEPT_CREDENTIALS` so init consents to the egress
host and the `token` default (`GITHUB_TOKEN`), recording only the variable name.
Carina children get stdin from `/dev/null` so credential consent is never prompted interactively.
The runner unsets an inherited `CARINA_ACC_OTHER_TOKEN` and, for the override rows,
exports the token under that name only in the Carina child's environment, never on a command line.

Paste back only the block between `===== carina-provider-github acceptance result`
and `===== end of result =====`, including both marker lines.

Offline check without a token:

```bash
DRY_RUN=1 ./acceptance-tests/oidc_subject/run.sh
```

This initializes the provider, checks the lock's credential consent, then renders
and validates every `step*.crn` fixture in order, with `GITHUB_TOKEN` removed.
It also checks refusal of a missing token, an unset override variable, and missing
consent in a fresh directory. Validation and these token-free checks were measured
on Carina at ea90f549b without a token.

## Expected lifecycle

Plan commands use `--detailed-exitcode`; apply and destroy use `--auto-approve`.

| Step | Fixture change | Expected exit codes | Measured against GitHub |
| --- | --- | --- | --- |
| 1: create | [step1.crn](oidc_subject/step1.crn): claims repo, context, job_workflow_ref | init 0; apply 0; plan 0 | Yes: PASS, 2026-12-15 (d0f8efb, carina ea90f54) |
| 1: consent recorded | carina-providers.lock after init | `consent = "explicit"`, `token = ["GITHUB_TOKEN"]` | Yes: PASS, 2026-12-15 (d0f8efb, carina ea90f54) |
| 2: update | [step2.crn](oidc_subject/step2.crn): claims repo, context | plan 2; apply 0; plan 0 | Yes: PASS, 2026-12-15 (d0f8efb, carina ea90f54) |
| 3: reset | [step3.crn](oidc_subject/step3.crn): omit claim_keys | plan 2; apply 0; plan 0 | Yes: PASS, 2026-12-15 (d0f8efb, carina ea90f54) |
| 4: customize | [step4.crn](oidc_subject/step4.crn): claim repo; prevent_destroy = false | apply 0; plan 0 | Yes: PASS, 2026-12-15 (d0f8efb, carina ea90f54) |
| 5: destroy | Reuse step4.crn | destroy 0; plan 2 | Yes: PASS, 2026-12-15 (d0f8efb, carina ea90f54) |
| 6: missing token | step4.crn, GITHUB_TOKEN removed | apply 1 + "secret attribute token is required"; then with token plan 2 | Yes: PASS, 2026-12-15 (d0f8efb, carina ea90f54) |
| 7: override | [step7.crn](oidc_subject/step7.crn): `token = env("CARINA_ACC_OTHER_TOKEN")` | neither set: plan 1 + "…CARINA_ACC_OTHER_TOKEN, which is not set"; only GITHUB_TOKEN: plan 1 (no fallback); only the override: apply 0; plan 0; destroy 0; plan 2 | Yes: PASS, 2026-12-15 (d0f8efb, carina ea90f54) |
| 8: missing consent | step4.crn in a fresh directory, CARINA_ACCEPT_CREDENTIALS removed | init 1 + "requires explicit consent…"; apply 1 + "Run `carina init`"; no provider lock written | Yes: PASS, 2026-12-15 (d0f8efb, carina ea90f54) |
| reset (RESET=1) | [step4.crn](oidc_subject/step4.crn) | init 0; apply 0; destroy 0; plan 2 | No (unmeasured) |

The measured run was a normal run (25 checks, cleanup not needed); the token-free rows were also measured offline with `DRY_RUN=1`. `RESET=1` has not been run against GitHub yet.

A passing run leaves the repository's default subject and removes its temporary state.
An interrupted or failed run may leave carina-test/oidc-subject with a customized subject; `RESET=1 ./acceptance-tests/oidc_subject/run.sh` puts it back to GitHub's default.
Failures retain the work directory and print its path.

## Offline checks and follow-ups

```bash
shellcheck acceptance-tests/shared/_helpers.sh acceptance-tests/oidc_subject/run.sh acceptance-tests/shell-tests/run_sh_test.sh
bash acceptance-tests/shell-tests/run_sh_test.sh
```

These checks require no real token, real Carina, or network access. The GitHub run is
local only: the maintainer supplies the token in their own terminal, and the repository
stores no token secret. CI runs only the offline shell tests.
