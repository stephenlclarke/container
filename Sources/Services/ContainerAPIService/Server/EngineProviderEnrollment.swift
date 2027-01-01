//===----------------------------------------------------------------------===//
// Copyright © 2026-2027 Apple Inc. and the container project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import ContainerEngineRuntimeSPI
import ContainerPlugin
import Darwin
import Foundation

/// Keep workload storage and the short socket path stable. Each compatible signed
/// upgrade gets a distinct provider root, Keychain namespace and gateway ledger.
package struct EngineProviderEnrollment {
    typealias Fingerprint = ContainerEngineProviderFingerprint
    typealias Context = ProviderHandoffProviderKeyEnrollmentContextV1
    package let providerRoot: URL
    let gatewayRoot: URL

    package init(appRoot: URL) throws {
        providerRoot = appRoot.appendingPathComponent("engine-provider", isDirectory: true)
        gatewayRoot = appRoot.appendingPathComponent("engine-gateway", isDirectory: true)
        try Self.ensurePrivate(providerRoot)
        try Self.ensurePrivate(gatewayRoot)
    }

    private static func ensurePrivate(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try validatePrivate(url)
    }

    private static func validatePrivate(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw ContainerEngineProviderIdentityError.unsafeSelectionDirectory(url.path) }
    }

    package func resolve(
        declaration: ContainerEngineProviderDeclaration, code: ProviderHandoffCodeIdentityV1, now: UInt64
    ) throws -> (directory: URL, fingerprint: ContainerEngineProviderFingerprint, identity: ProviderHandoffProviderIdentityV1) {
        try resolve(declaration: declaration, code: code, now: now) { context, existing in
            let store = ProviderHandoffProviderKeyStore(account: "provider-private-keys-v1.\(context.stateRootUUID)")
            return existing ? try store.load(expectedContext: context) : try store.loadOrCreate(context: context)
        }
    }

    /// The same lock protects the provider listener. Never change generations
    /// while a provider is serving, or recover by treating a key error as absence.
    func resolve<Identity>(
        declaration: ContainerEngineProviderDeclaration, code: ProviderHandoffCodeIdentityV1, now: UInt64,
        enroll: (Context, Bool) throws -> Identity
    ) throws -> (directory: URL, fingerprint: Fingerprint, identity: Identity) {
        let lock = open(providerRoot.appendingPathComponent("provider.sock.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw POSIXError(.EACCES) }
        defer { close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
            info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0, flock(lock, LOCK_EX | LOCK_NB) == 0
        else { throw POSIXError(.EBUSY) }

        let active = try EngineProviderGeneration.active(in: providerRoot)
        let directory = active.map { providerRoot.appendingPathComponent($0.uuidString.lowercased()) } ?? providerRoot
        let gateway = active.map { gatewayRoot.appendingPathComponent($0.uuidString.lowercased()) } ?? gatewayRoot
        if active != nil {
            try Self.validatePrivate(directory)
            try Self.validatePrivate(gateway)
        }
        let selection = ContainerEngineProviderSelectionStore(path: gateway.appendingPathComponent("engine-provider.json"))
        let root = ContainerEngineStateRootIdentityStore(path: directory.appendingPathComponent("state-root-id"))
        let previous: Fingerprint?
        do {
            previous = try selection.load()
        } catch let error as POSIXError where error.code == .ENOENT {
            var handoff = stat()
            guard active == nil, lstat(gateway.appendingPathComponent("provider-handoff").path, &handoff) != 0, errno == ENOENT
            else { throw ContainerEngineProviderIdentityError.invalidStateRootIdentity }
            previous = nil
        }
        let id = previous == nil ? try root.loadOrCreate() : try root.load()
        guard (active ?? id) == id, (previous?.stateRootUUID ?? id) == id else {
            throw ContainerEngineProviderIdentityError.invalidStateRootIdentity
        }
        let expected = try Fingerprint(declaration: declaration, stateRootUUID: id)
        guard let previous, previous != expected else {
            let identity = try enroll(Self.context(expected, code, now), previous != nil)
            return (directory, expected, identity)
        }

        try Self.requireCompatible(previous, declaration, code)
        _ = try enroll(Self.context(previous, code, now), true)
        try Self.requireIdle(previous, directory: directory, gateway: gateway)
        let next = UUID()
        let destination = providerRoot.appendingPathComponent(next.uuidString.lowercased())
        try Self.ensurePrivate(destination)
        let nextGateway = gatewayRoot.appendingPathComponent(next.uuidString.lowercased())
        try Self.ensurePrivate(nextGateway)
        let newRoot = ContainerEngineStateRootIdentityStore(path: destination.appendingPathComponent("state-root-id"))
        guard try newRoot.loadOrCreate(initial: next) == next else { throw ContainerEngineProviderIdentityError.invalidStateRootIdentity }
        let fingerprint = try Fingerprint(declaration: declaration, stateRootUUID: next)
        let identity = try enroll(Self.context(fingerprint, code, now), false)
        // Persist the matching selection before publishing the pointer. A restart
        // before the first gateway connection must still verify the existing key.
        let nextSelection = ContainerEngineProviderSelectionStore(path: nextGateway.appendingPathComponent("engine-provider.json"))
        guard try nextSelection.select(declaration, stateRootUUID: next) == fingerprint else {
            throw ContainerEngineProviderIdentityError.invalidStateRootIdentity
        }
        try EngineProviderGeneration.activate(next, in: providerRoot)
        return (destination, fingerprint, identity)
    }

    private static func context(_ fingerprint: Fingerprint, _ code: ProviderHandoffCodeIdentityV1, _ now: UInt64) -> Context {
        Context(
            providerFingerprint: fingerprint.digest,
            stateRootUUID: fingerprint.stateRootUUID.uuidString.lowercased(),
            owningBundleIdentifier: code.signingIdentifier,
            codeRequirementDigestSHA256: code.designatedRequirementDigestSHA256,
            teamIdentifier: code.teamIdentifier,
            providerRegistrationDigestSHA256: String(fingerprint.digest.dropFirst("sha256:".count)),
            enrolledAtUnixSeconds: now, notBeforeUnixSeconds: now, notAfterUnixSeconds: UInt64.max
        )
    }

    private static func requireCompatible(_ prior: Fingerprint, _ next: ContainerEngineProviderDeclaration, _ code: ProviderHandoffCodeIdentityV1) throws {
        let old = prior.declaration
        guard code.teamIdentifier?.isEmpty == false, old.kind == .containerAuthority, old.profile == .enhanced,
            old.kind == next.kind, old.profile == next.profile, old.stateSchemaVersion == next.stateSchemaVersion,
            old.runtimeRevisions["container"] != next.runtimeRevisions["container"],
            [old, next].allSatisfy({ declaration in
                guard let commit = declaration.runtimeRevisions["container"] else { return false }
                return commit.utf8.count == 40 && commit.allSatisfy(\.isHexDigit)
            }), Set(old.capabilities).isSubset(of: Set(next.capabilities))
        else { throw ContainerEngineProviderIdentityError.providerMismatch(selected: prior.digest) }
    }

    private static func requireIdle(_ prior: Fingerprint, directory: URL, gateway: URL) throws {
        let handoff = gateway.appendingPathComponent("provider-handoff")
        try validatePrivate(handoff)
        let entries = try FileManager.default.contentsOfDirectory(atPath: handoff.path)
        guard Set(entries) == [ProviderHandoffGatewayStore.stateFileName, ProviderHandoffGatewayStore.lockFileName] else {
            throw ContainerEngineProviderIdentityError.providerMismatch(selected: prior.digest)
        }
        let ledger = ProviderHandoffGatewayStore(root: handoff)
        let state = try ledger.load()
        let selection = state.providerSelection
        guard state.activeTokenID == nil, state.transactions.isEmpty, state.authoritativeCommitRevision == 0,
            state.storeRevision == 1, selection.selectionRevision == 1, selection.trustRegistryRevision == 1,
            selection.selectedProviderFingerprint == prior.digest,
            selection.providerRegistrationDigestSHA256 == String(prior.digest.dropFirst("sha256:".count)),
            selection.selectedStateRootUUID == prior.stateRootUUID.uuidString.lowercased(),
            state.socketDiscovery.discoveryRevision == 1, state.socketDiscovery.ownerUID == UInt32(geteuid()),
            state.socketDiscovery.selectedProviderFingerprint == prior.digest,
            state.socketDiscovery.selectedStateRootUUID == selection.selectedStateRootUUID
        else { throw ContainerEngineProviderIdentityError.providerMismatch(selected: prior.digest) }
        let allowed: [String: Set<String>] = [
            "handoff-logging-protected-receipts": [".logging-handoff-receipts.key"],
            "handoff-logging-promotions": [".logging-handoff-promotions.key", ".logging-handoff-promotions.lock"],
        ]
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasPrefix("handoff-") {
            let url = directory.appendingPathComponent(name)
            try validatePrivate(url)
            let entries = try FileManager.default.contentsOfDirectory(atPath: url.path)
            guard Set(entries).isSubset(of: allowed[name, default: []]) else {
                throw ContainerEngineProviderIdentityError.providerMismatch(selected: prior.digest)
            }
        }
    }
}
