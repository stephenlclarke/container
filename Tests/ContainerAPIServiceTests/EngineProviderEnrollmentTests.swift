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
import Testing

@testable import ContainerAPIService

struct EngineProviderEnrollmentTests {
    typealias Enrollment = EngineProviderEnrollment
    let code = ProviderHandoffCodeIdentityV1(
        signingIdentifier: "test.provider", teamIdentifier: "TESTTEAM",
        designatedRequirementDigestSHA256: String(repeating: "d", count: 64)
    )

    func build(_ revision: String, schema: UInt64 = 1) throws -> ContainerEngineProviderDeclaration {
        try ContainerEngineProviderDeclaration(
            profile: .enhanced, kind: .containerAuthority, implementationVersion: revision,
            runtimeRevisions: ["container": String(repeating: revision, count: 40)],
            stateSchemaVersion: schema, capabilities: []
        )
    }

    private func withRoot(_ body: (Enrollment) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(Enrollment(appRoot: root))
    }

    // Persist the initial selection and ledger that the gateway writes on first connection.
    private func connect(_ enrollment: Enrollment, _ selected: Enrollment.Fingerprint) throws {
        let active = try EngineProviderGeneration.active(in: enrollment.providerRoot)
        let gateway = active.map { enrollment.gatewayRoot.appendingPathComponent($0.uuidString.lowercased()) } ?? enrollment.gatewayRoot
        let stored = try ContainerEngineProviderSelectionStore(path: gateway.appendingPathComponent("engine-provider.json"))
            .select(selected.declaration, stateRootUUID: selected.stateRootUUID)
        #expect(selected == stored)
        let ledger = ProviderHandoffGatewayStore(root: gateway.appendingPathComponent("provider-handoff"))
        let registrationDigest = String(selected.digest.dropFirst("sha256:".count))
        _ = try ledger.loadOrCreate(
            initial: ProviderHandoffGatewayStateMachine.initialState(
                providerSelection: ProviderHandoffProviderSelectionRecordV1(
                    selectionRevision: 1, selectedProviderFingerprint: selected.digest, selectedStateRootUUID: selected.stateRootUUID.uuidString.lowercased(),
                    providerRegistrationDigestSHA256: registrationDigest, trustRegistryRevision: 1
                ),
                socketDiscovery: ProviderHandoffSocketDiscoveryRecordV1(
                    discoveryRevision: 1, socketInstanceUUID: UUID().uuidString.lowercased(), ownerUID: UInt32(geteuid()),
                    minimumEngineAPIVersion: "1.44", maximumEngineAPIVersion: "1.53", selectedProviderFingerprint: selected.digest,
                    selectedStateRootUUID: selected.stateRootUUID.uuidString.lowercased()
                )
            ))
    }

    @Test func consecutiveUpgradesKeepPreviousSelectionsAndReuseKeysOnRestart() throws {
        try withRoot { enrollment in
            var keys = [String: String]()
            func enroll(_ context: Enrollment.Context, _ existing: Bool) throws -> String {
                if existing {
                    try #require(keys[context.stateRootUUID] == context.providerFingerprint)
                } else {
                    try #require(keys[context.stateRootUUID] == nil)
                    keys[context.stateRootUUID] = context.providerFingerprint
                }
                return context.stateRootUUID
            }
            var roots = [URL]()
            for revision in ["a", "b", "c"] {
                let declaration = try build(revision)
                let result = try enrollment.resolve(declaration: declaration, code: code, now: 1, enroll: enroll)
                #expect(result.identity == result.fingerprint.stateRootUUID.uuidString.lowercased())
                roots.append(result.directory)
                if revision != "a" {
                    // Simulate a restart before the gateway's first connection.
                    let resumed = try enrollment.resolve(declaration: declaration, code: code, now: 2, enroll: enroll)
                    #expect(resumed.fingerprint == result.fingerprint)
                }
                try connect(enrollment, result.fingerprint)
                let restart = try enrollment.resolve(declaration: declaration, code: code, now: 3, enroll: enroll)
                #expect(restart.fingerprint == result.fingerprint)
            }
            #expect(keys.count == 3)
            for root in roots {
                let id = try ContainerEngineStateRootIdentityStore(path: root.appendingPathComponent("state-root-id")).load()
                #expect(keys[id.uuidString.lowercased()] != nil)
            }
        }
    }

    @Test func failedKeyValidationOrCreationDoesNotSwitchGenerations() throws {
        try withRoot { enrollment in
            let old = try enrollment.resolve(declaration: build("a"), code: code, now: 1) { _, _ in }
            try connect(enrollment, old.fingerprint)
            for failExisting in [true, false] {
                var calls = [Bool]()
                #expect(throws: POSIXError(.EACCES)) {
                    try enrollment.resolve(declaration: build("b"), code: code, now: 2) { _, existing in
                        calls.append(existing)
                        if existing == failExisting { throw POSIXError(.EACCES) }
                    }
                }
                #expect(calls == (failExisting ? [true] : [true, false]))
                let marker = try EngineProviderGeneration.active(in: enrollment.providerRoot)
                #expect(marker == nil)
            }
        }
    }

    @Test func refusesIncompatibleUnsignedOrPendingHandoff() throws {
        try withRoot { enrollment in
            let old = try enrollment.resolve(declaration: build("a"), code: code, now: 1) { _, _ in }
            try connect(enrollment, old.fingerprint)
            var unsigned = code
            unsigned.teamIdentifier = nil
            for (declaration, signer) in [(try build("b", schema: 2), code), (try build("b"), unsigned)] {
                #expect(throws: ContainerEngineProviderIdentityError.self) {
                    try enrollment.resolve(declaration: declaration, code: signer, now: 2) { _, _ in Issue.record("unexpected key access") }
                }
            }
            let receipts = old.directory.appendingPathComponent("handoff-objects")
            try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data([1]).write(to: receipts.appendingPathComponent("pending"))
            #expect(throws: ContainerEngineProviderIdentityError.self) {
                try enrollment.resolve(declaration: build("b"), code: code, now: 3) { _, existing in #expect(existing) }
            }
            let marker = try EngineProviderGeneration.active(in: enrollment.providerRoot)
            #expect(marker == nil)
        }
    }

    @Test func refusesSymlinkedMarkerAndLiveProvider() throws {
        try withRoot { enrollment in
            let lock = open(enrollment.providerRoot.appendingPathComponent("provider.sock.lock").path, O_RDWR | O_CREAT, 0o600)
            defer { close(lock) }
            try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
            #expect(throws: POSIXError(.EBUSY)) {
                try enrollment.resolve(declaration: build("a"), code: code, now: 1) { _, _ in Issue.record("unexpected key access") }
            }
            try #require(flock(lock, LOCK_UN) == 0)
            try FileManager.default.createSymbolicLink(at: enrollment.providerRoot.appendingPathComponent("active-generation"), withDestinationURL: enrollment.gatewayRoot)
            #expect(throws: POSIXError.self) {
                try enrollment.resolve(declaration: build("a"), code: code, now: 1) { _, _ in Issue.record("unexpected key access") }
            }
        }
    }

    @Test func refusesMissingSelectionAndPendingGatewayProofs() throws {
        try withRoot { enrollment in
            let old = try enrollment.resolve(declaration: build("a"), code: code, now: 1) { _, _ in }
            try connect(enrollment, old.fingerprint)
            let proofs = enrollment.gatewayRoot.appendingPathComponent("provider-handoff/possession-proofs")
            try FileManager.default.createDirectory(at: proofs, withIntermediateDirectories: false)
            #expect(throws: ContainerEngineProviderIdentityError.self) {
                try enrollment.resolve(declaration: build("b"), code: code, now: 2) { _, existing in #expect(existing) }
            }
            try FileManager.default.removeItem(at: enrollment.gatewayRoot.appendingPathComponent("engine-provider.json"))
            #expect(throws: ContainerEngineProviderIdentityError.self) {
                try enrollment.resolve(declaration: build("a"), code: code, now: 3) { _, _ in Issue.record("unexpected key access") }
            }
            let active = try EngineProviderGeneration.active(in: enrollment.providerRoot)
            #expect(active == nil)
        }
    }
}
