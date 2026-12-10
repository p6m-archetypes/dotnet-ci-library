# The rendered workflows

dotnet-ci-library renders the CI and release workflows every .NET service archetype ships. A
change here reaches every service generated after the library's `v1` tag moves, so the rules below
are checked against a render of the library itself, before release.

Each normative sentence carries a `<!-- claim: id -->` anchor. A proof in [proofs/](../../proofs/)
names the claims it proves with `covers`, and CI fails when a claim has no passing proof or a proof
has no claim.

## What renders

<!-- claim: renders-two-workflows -->
The library renders exactly two files: `.github/workflows/build.yaml`, the one pipeline for pull
requests, merges to `main` and manual releases, and `.github/workflows/promote.yaml`, the manual
promotion of a release to an environment. The project name fills the build's `IMAGE_NAME` and
`APPLICATION_NAME`, and no template marker survives the render.

## Valid workflows

<!-- claim: actionlint-clean -->
Both rendered workflows pass actionlint, including its shellcheck pass over every `run:` script.
A workflow GitHub would reject, an expression that names an unknown context, or a script that word
splits by accident fails here instead of in a generated service's first run.

## The actions they call

<!-- claim: actions-on-major-tags -->
Every `uses:` names an action by `owner/repo@vN`, a floating major-version tag. A branch, a minor
tag or a missing ref fails, so a generated service never rides an action's development branch.

<!-- claim: node24-majors -->
The GitHub-authored actions are on their Node 24 majors or later: `actions/checkout@v5`,
`actions/upload-artifact@v6` and `actions/download-artifact@v7`. A slip back to a Node 20 major
fails.

<!-- claim: inputs-match-actions -->
Every input a step passes in `with:` is one the action declares in its `action.yml` at the tag
the step pins, and every input the action marks required with no default is passed. An action that
renames or removes an input fails this check before a generated service's build does.

## The multi-arch manifest

<!-- claim: manifest-needs-every-digest -->
The build's `Assemble the multi-arch manifest` step makes one source per platform digest file the
image jobs uploaded, and fails before it creates a manifest when it can't read those files. A
missing digest never publishes a manifest with fewer platforms, or none, under the version tag.
