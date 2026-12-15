# GitHub Provider

The GitHub provider manages a narrow set of GitHub settings through the GitHub REST API. Declare resources with names such as `github.actions.OidcSubject`. The `provider github` block accepts one secret attribute, `token`.

```crn
provider github {
}

github.actions.OidcSubject {
  repository = "carina-rs/carina"
  claim_keys = [repo, context, job_workflow_ref]
}
```

## Authentication

The `token` attribute is a required string Secret. When it is omitted, the host reads the declared default variable `GITHUB_TOKEN` after `carina init` credential consent and supplies the value through protected provider configuration. The guest receives no credential environment. A fine-grained personal access token needs Actions write permission on each managed repository; a classic token needs the `repo` scope.

```console
carina init
carina plan .
```

Set `GITHUB_TOKEN` in your shell before planning. For scripts and CI, accept the credential default with `carina init --accept-credentials <source>`; egress consent uses the separate `--accept-egress <source>` flag (or the `CARINA_ACCEPT_CREDENTIALS` / `CARINA_ACCEPT_EGRESS` environment variables). Init records variable names without reading their values.

To select another environment variable explicitly, add `token` to the provider block:

```crn
provider github {
  token = env("OTHER_VAR")
}
```

## Scope

The provider stays narrow on purpose: new resources are added when a real use case appears. Each resource page lists its arguments and the values the provider reads back.
