# Security Policy

## Reporting a vulnerability

Please report suspected vulnerabilities privately through GitHub's private
vulnerability reporting (the "Report a vulnerability" button on the
repository's Security tab). Do not open a public issue.

Include what you found, how to reproduce it, and what an attacker could do
with it. You'll get an acknowledgement within a few days.

## Scope

- The iOS and macOS apps and the `InfluxKit` package.
- The sign-in service in `server/oauth-worker` (influx.bespokebits.dev and
  flux.bespokebits.dev).

## Secrets

No secrets live in this repository. Sign-in credentials are kept in the
keychain.

This repository is a published copy of a source repository, and the two
treat a pull request differently:

- **Here, nothing runs on a pull request.** GitHub Actions is off in this
  copy, so the workflow files you see run only in the source. A maintainer
  reads an outside pull request by hand ([CONTRIBUTING.md](CONTRIBUTING.md)).
- **In the source, a pull request's code runs in CI with a read-only
  `GITHUB_TOKEN` and no secrets.** The few workflows that hold more (the
  review status, the publication check, the deploy) run only the default
  branch's own code and read a pull request as data.

Deploy credentials live in a protected GitHub environment that only `main`
can use. Release credentials are kept outside the repository and outside CI.
