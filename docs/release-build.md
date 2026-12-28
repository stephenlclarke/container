# Build, test and publish Container

The fork uses Apple silicon and Xcode 27.3 (27C47). The compiler, SDK settings,
architecture, package revisions and static library inventories must match
[the SDK lock](../Tools/StaticSDK/sdk.lock.json). The
[component lock](../Tools/StaticSDK/components.lock.json) pins the semantic
helper, Linux cluster shim, journald and GELF images and Swift protobuf generators.

## Reproduce the release tests

Use a clean checkout, an authenticated GitHub CLI and a fresh directory on
a volume with enough free space. Run these commands from the repository root.

```bash
work=$(mktemp -d)
make restore-sdk SDK_ROOT="$work/sdk"
make test-release SDK_ROOT="$work/sdk" TESTED_DIR="$work/tested"
make check-tested TESTED_DIR="$work/tested"
```

The first command verifies downloaded archives and the contents of each
cached directory. A missing or stale pin stops the build. CI never falls back
to compiling dependencies. For development builds from source, see
[BUILDING.md](../BUILDING.md).

The second command builds release products and tests in one SwiftPM invocation.
It records product hashes, runs the unit suite with `--skip-build`, then checks
that the files still match. The CLI checks cover the version and help output.
VM integration tests remain separate. The release keeps testability and
symbols so it can ship the tested code. This increases the download size.
SonarQube needs an instrumented test build. It reuses the same libraries and
does not supply any release products.

On a PR with Sonar enabled, CI compares the merge tree with the PR head.
If the trees match, one instrumented unit run covers both. Packaging script
tests still run. If the trees differ, CI tests the merge and measures the
PR head separately. Publication always builds and tests the optimised
binary for its actual commit. Its embedded version must match that commit.

## Publish or recover

A relevant push to protected main starts **Prebuilt Binaries**. The dedicated Apple silicon runner `container-only-mbp` builds, signs and publishes in separate jobs. It must be online with the pinned Xcode installation. A change limited to publication controls does not rebuild the product. Release branches and numeric installer tags retain their existing runner policy.

1. The build uploads the tested tar and its digest. The receipt binds 13 executables to the source commit and both dependency locks.
2. The signing job checks the archive, receipt and pinned components before importing the Developer ID certificate into a temporary keychain. It signs staged copies and compares their payloads with the tested binaries. It restores the original keychain list and verifies the signed archive. It cannot publish a release.
3. A GitHub-hosted Linux job attests the signed digest. It needs no signing key or Mac. The publisher checks the downloaded archive against that digest. It creates a prerelease for the tested commit, then downloads and compares both assets. It never replaces an existing release.

Use **Re-run failed jobs** on the same run first. A publication retry reuses the signed archive. For an older failed main build whose signing workflow cannot run, select **Prebuilt Binaries** on protected main and enter the original numeric Actions run ID in `recover_run`. For example, build #389 has run ID `52238724051`. Leaving both fields empty requests a new build.

If a recovery signed and attested the archive on its first attempt but publication failed, first retry the failed job. If the publisher itself needed a fix, check that the original lightweight tag points to the tested commit. Supply both `recover_run` (original build ID) and `signed_run` (failed recovery ID) on protected main. The publisher checks the original run receipt, retained archive digest and attestation for that signing run. It skips compilation, signing and attestation creation. It verifies an existing tag without asking GitHub to create it again. Missing evidence stops publication.

Signing recovery requires the original successful MBP build from attempt 1, an unexpired tested archive, no signed archive and an unpublished tag. The archive is retained for 14 days. Recovery verifies its GitHub digest, checks out the original commit and reuses the original release number. The release tag identifies the tested source. GitHub provenance identifies the workflow commit that recovered it. Verify both when examining a recovered release. A missing or invalid input stops recovery without compiling.

## Refresh changed dependencies

Commit the source or pin change on a branch first. Keep the SwiftPM scratch
directory between refreshes. A cold producer may need to compile prerequisites
to reconstruct the graph. Only changed layers get new archives.

```bash
out=$(mktemp -d)
python3 -B Tools/StaticSDK/produce.py --scratch "$HOME/Library/Caches/ContainerFamily/producer" --output "$out"
diff -u Tools/StaticSDK/sdk.lock.json "$out/sdk.lock.json"
```

An unchanged lock skips Swift entirely. For each changed layer, publish
`<layer>.tar.gz` to the repository named by that layer under `stephenlclarke`.
Use `container` for `swift-dependencies`. Use the exact tag and target in
the candidate lock. For example, with the repository and layer set in the shell:

```bash
tag=$(jq -r --arg l "$layer" '.layers[$l].tag' "$out/sdk.lock.json")
target=$(jq -r --arg l "$layer" '.layers[$l].target' "$out/sdk.lock.json")
gh release create "$tag" "$out/$layer.tar.gz" --repo "$repo" --target "$target" --prerelease --latest=false
```

Copy the candidate SDK lock into `Tools/StaticSDK` after publication.
Rebuild only the changed components from their pinned sources.

| Component | Producer |
| --- | --- |
| semantic-helper | Run `make test-semantic-helper` on macOS. |
| cluster-shim | Run **Linux cluster shim** on the branch and extract the binary to `cluster-shim/bin/cluster-shim`. |
| journald or gelf | Run the matching `make journald-service` or `make gelf-service` on Linux. |
| generators | Build `protoc-gen-swift` and `protoc-gen-grpc-swift-2` with SwiftPM in release mode at the locked revisions. Copy them into `.local/generators` and check `make protos CACHED_PROTO_TOOLS="$PWD/.local/generators"`. |

Use `python3 -B Tools/StaticSDK/components.py --pack "$out" semantic-helper`
with the names of the changed components. Publish the resulting archives
to the Container fork using the tag and target under each component name
in `$out/components.lock.json`. Copy that lock into `Tools/StaticSDK`.
Verify the downloads with an empty cache and run the release tests before
committing the locks.

```bash
cache=$(mktemp -d)
make restore-sdk CI_INPUT_CACHE="$cache" SDK_ROOT="$work/sdk"
python3 -B Tools/StaticSDK/components.py --cache "$cache" cluster-shim journald gelf generators
```

## Publish API documentation

Run **Publish API documentation** separately after the release. Select the
released tag or branch. The workflow generates DocC, saves the site and deploys
GitHub Pages. Retrying it has no effect on the binary release.
