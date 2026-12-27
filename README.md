# carina-provider-github

GitHub provider for [Carina](https://github.com/carina-rs/carina).

Manages a narrow set of GitHub resources via the GitHub REST API.

## Status

Pre-release. Ships as a `wasm32-wasip2` component using the Carina plugin
SDK. See [`docs/design.md`](docs/design.md) for the design.

## Initial resource scope

| Carina resource              | Wraps                                                        |
| ---------------------------- | ------------------------------------------------------------ |
| `github.actions.OidcSubject` | `GET` / `PUT /repos/{owner}/{repo}/actions/oidc/customization/sub` |

Stay narrow on purpose. New resources are added when a real use case
appears, not preemptively.

## OIDC subject customization

```crn
github.actions.OidcSubject {
  repository = "carina-rs/carina"
  claim_keys = [repo, context, job_workflow_ref]
}
```

`claim_keys` is an ordered, non-empty list of unique claims. Omit it to
use GitHub's default subject. Deleting the resource also resets the
subject to that default. Destruction protection is enabled by default;
opting out requires `directives { prevent_destroy = false }`.

Authentication uses the secret `token` provider attribute, with Actions write permission on the
repository for a fine-grained PAT, or the `repo` scope for a classic PAT.
When `token` is omitted, the host reads `GITHUB_TOKEN` after `carina init`
credential consent and supplies it through protected configuration. To use
another variable, set `token = env("OTHER_VAR")` in the provider block.
The guest receives no credential environment.

Initialization registers the token with Carina's diagnostics session before
authorizing any HTTP request. Registration failures stop initialization;
the host masks registered tokens in returned errors and typed diagnostics.
Guest stdout and stderr are discarded. This component requires Carina
protocol 30 (minimum 30) and `carina:provider@0.5.0`. The pinned host uses
provider lock format 6, saved-plan format 55, and state format 23.

## Verifying a release download

`carina init` verifies what it installs from the registry. To check a file taken from the [GitHub Releases page](https://github.com/carina-rs/carina-provider-github/releases) instead, use the GitHub CLI. Every `v*` release after v0.9.0 carries a build provenance attestation for the WASM and the docs bundle. Look up the commit of the release tag, then require the file to have been built from that tag and commit by the shared build workflow:

```bash
commit=$(gh api repos/carina-rs/carina-provider-github/commits/v<version> --jq .sha) &&
gh attestation verify carina-provider-github-v<version>.wasm \
  --repo carina-rs/carina-provider-github \
  --source-ref refs/tags/v<version> \
  --source-digest "$commit" \
  --signer-workflow carina-rs/provider-release/.github/workflows/build.yml
```

The docs bundle, `carina-provider-github-v<version>-docs.tar.gz`, is checked the same way. The command exits non-zero if the file has no attestation that matches all of these. Keep the `&&`: if the lookup fails, `$commit` can be empty, and gh skips the check for an empty digest.

## Local development

Use a Carina CLI compatible with the SDK revision pinned in `Cargo.toml`.
Rustup 1.28.0+ reads `rust-toolchain.toml` for the compiler, components and
`wasm32-wasip2` target. Install them and build the component:

```sh
rustup toolchain install
cargo build -p carina-provider-github --target wasm32-wasip2 --release
```

Toolchain upgrades require an explicit PR updating `rust-toolchain.toml`.
Keep `.github/wasm-toolchain` equal to its channel for provider-release builds.

In a separate directory, create `main.crn` using an absolute path to the
built component. Use a repository in `carina-test` for acceptance testing:

```crn
provider github {
  source = "file:///absolute/path/to/target/wasm32-wasip2/release/carina-provider-github.wasm"
}

github.actions.OidcSubject {
  repository = "carina-test/oidc-subject"
  claim_keys = [repo, context, job_workflow_ref]
}
```

Set `GITHUB_TOKEN` in your environment, then install the local component
and consent to its credential defaults:

```sh
carina init
carina plan
carina apply
```

`carina init` records separate consent for the component's egress to
`api.github.com` and its `token` default, `GITHUB_TOKEN`. Without a
terminal (in scripts or CI), pass the source as `carina init` prints it:
`carina init --accept-egress <source> --accept-credentials <source>`
(or `CARINA_ACCEPT_EGRESS` / `CARINA_ACCEPT_CREDENTIALS`).
Init records variable names, without reading credential values.

To read the token from another variable, add `token` to the provider
block above:

```crn
provider github {
  source = "file:///absolute/path/to/target/wasm32-wasip2/release/carina-provider-github.wasm"
  token  = env("OTHER_VAR")
}
```

Run `carina init` again after each rebuild to refresh the installed copy;
each rebuild asks for consent again.
Native tests use a fake GitHub API and run with `cargo test`.

## License

MIT — see [LICENSE](LICENSE).
