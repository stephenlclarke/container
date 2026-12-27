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

A relevant push to main or a release branch starts **Prebuilt Binaries**.
A numeric version tag uses the same pipeline with matching debug symbols
and produces a draft installer release. Each run builds its own commit.
The dedicated Mac handles the owner's signed PRs and protected main builds.
It uses the pinned Xcode installation and the SSD when available. The main
coverage job uploads its report to a separate Ubuntu scanner. The local
runner has no signing or attestation permissions. GitHub-hosted Macs sign
and attest the tested archive. Other refs use the hosted builder and must
match the same SDK lock.

1. The build job uploads a tar file after tests pass. The receipt binds all
   13 executables to the commit and both locks. The job also returns the tar digest.
2. The signer checks the digest and receipt before it loads the key. It signs
   staged copies without stripping. It compares the payloads after giving
   temporary copies identical ad hoc signatures. It verifies and attests
   the branch archive and saves it with the checksum.
3. The publisher downloads the signed archive by artefact ID. It checks the
   release tag, downloads both published files and compares their bytes.
   It refuses to overwrite a different release.

For a signing or publication failure, use **Re-run failed jobs** on that run.
The tested tar is retained for 14 days. Retry the publisher alone when the
signed archive is available. Start a new run if the artefacts have expired.
Do not move an existing tag or replace an asset with different bytes.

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
