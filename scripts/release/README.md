# Release publication

`release.yml` builds a `vX.Y.Z` tag's five platform targets, publishes the
versioned installer payloads and the channel (`latest.json`, the `stable`
pointer, `install.sh`, `install.ps1`) to R2, and attaches the release assets to
the tag's GitHub release. There is one update channel: a prerelease tag is
refused. `fork-release.yml` publishes the drvova build on GitHub Releases and
runs `release.yml`'s promote layout, hash-continuity, and merge steps verbatim.

Installers and native/npm updaters read the R2 channel manifest and the
versioned payload paths anonymously. Stable GitHub asset URLs keep their
existing behavior. No historical releases or assets are removed: the beta
versions and the rolling `nightly` release an earlier release published stay
where they are.

`python3 scripts/release/test_channel_version.py` executes the publish step's
channel-advance comparator; `crates/pa-cli/tests/release_workflow.rs` and
`crates/pa-core/tests/release_channel_manifest.rs` run the promote steps
against fixture trees. None of them performs a network request or a real
publication.
