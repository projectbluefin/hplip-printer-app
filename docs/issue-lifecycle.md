# Bug fix lifecycle

This page explains what happens to a bug report after a fix is accepted, and
what we ask of the reporter at the end. Prow still handles triage, `kind/*`
and every other label; see
[how issues and PRs work here](https://github.com/projectbluefin/common/blob/main/docs/skills/label-workflow.md).

## Merged is not delivered

A fix that is merged to `main` has not reached your printer yet. The app ships
as a signed OCI image, `ghcr.io/projectbluefin/hplip-printer-app`, built and
published by `.github/workflows/registry-actions.yml`. Each published image
gets an immutable `sha-<commit>` tag; version tags such as `3.26.4-1` and
`stable` move.

## Stages

- `awaiting-release`: the accepted fix is merged, but no published image that
  contains it has been recorded yet.
- `needs-verification`: a maintainer has recorded delivery evidence, and the
  reporter is asked to test the fix.

A maintainer (a human, not automation) records the delivery evidence on the
issue in this form:

```text
Fix revision: <commit SHA on main that contains the fix>
Release/build: <link to the registry-actions run that published it>
Image: ghcr.io/projectbluefin/hplip-printer-app@sha256:<digest> (sha-<commit>)
Verify: <what the reporter should run or print to check the fix>
```

## What the reporter does

Once the issue is labelled `needs-verification`, the reporter pulls the image
named above (by digest or `sha-<commit>` tag), repeats the steps from the
original report, and comments on the issue with the result:

- If the bug is gone, say so; the issue can then be closed.
- If it is still there, say what you saw and include the image reference you
  ran, so a maintainer can reopen the work.

Until writes are enabled, the lifecycle workflow only previews these labels;
it does not apply them.
