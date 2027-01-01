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

import ContainerAPIClient
import ContainerizationError
import Darwin
import Foundation
import Logging
import Testing

@testable import ContainerCluster

// MARK: - ClusterCreate flag parsing

@Suite("ClusterCreate --cni flag")
struct ClusterCreateCNIFlagTests {
    @Test func plansWorkersInGroupOrder() throws {
        let command = try ClusterCreate.parse([
            "--name", "dev", "--workers", "count=2,cpus=2,memory=8g", "--workers", "1", "--cni", "NONE", "--shared-image-store",
        ])
        let (configuration, bootstrapper) = try command.plan(containerSystemConfig: .init(), cniManifest: nil)
        #expect(configuration.nodes.map(\.name) == ["dev", "dev-worker-1", "dev-worker-2", "dev-worker-3"])
        #expect(bootstrapper.workers.map { $0.name } == ["dev-worker-1", "dev-worker-2", "dev-worker-3"])
        #expect(bootstrapper.sharedImageStore)
    }

    @Test func installsKubeconfigAfterSuccessfulInit() async throws {
        var commands: [[String]] = []
        try await ClusterBootstrapper.initializeControlPlane(nodeID: "dev", configYAML: "kind: InitConfiguration", log: .init(label: "test")) { executable, arguments in
            commands.append([executable] + arguments)
            return (0, "")
        }
        try #require(commands.count == 3)
        #expect(commands[0].first == "/bin/sh")
        #expect(commands[0].last?.contains("kind: InitConfiguration") == true)
        #expect(commands[0].last?.contains(ClusterHelper.kubeadmConfigPath) == true)
        #expect(Array(commands[1].prefix(4)) == [ClusterHelper.kubeadmPath, "init", "--config", ClusterHelper.kubeadmConfigPath])
        #expect(commands[2].last?.contains("cp \(ClusterHelper.kubeconfigPath) /root/.kube/config") == true)
    }

    @Test(arguments: [1, 2, 3])
    func stopsAtFirstControlPlaneFailure(step: Int) async throws {
        var calls = 0
        do {
            try await ClusterBootstrapper.initializeControlPlane(nodeID: "dev", configYAML: "yaml", log: .init(label: "test")) { _, _ in
                calls += 1
                return calls == step ? (1, "step failed") : (0, "")
            }
            Issue.record("Unexpected success")
        } catch let error as ContainerizationError {
            #expect(error.code == .internalError)
            #expect(error.message.contains("step failed"))
        }
        #expect(calls == step)
    }

    @Test func cniDefaultsToNilWhenNotProvided() throws {
        let command = try ClusterCreate.parse([])
        #expect(command.cni == nil)
    }

    @Test func cniCapturesProvidedPath() throws {
        let command = try ClusterCreate.parse(["--cni", "/tmp/my-cni.yaml"])
        #expect(command.cni == "/tmp/my-cni.yaml")
    }

    @Test func validationAcceptsNoManifest() throws {
        #expect(try ClusterCreate.snapshotCNIManifest(at: nil) == nil)
    }

    @Test func validationAcceptsExistingManifest() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".yaml")
        try "kind: ConfigMap\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(try ClusterCreate.snapshotCNIManifest(at: url.path) == "kind: ConfigMap\n")
    }

    @Test func validationAcceptsSymlinkToExistingManifest() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let manifest = directory.appendingPathComponent("generated.yaml")
        let link = directory.appendingPathComponent("cni.yaml")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "kind: ConfigMap\n".write(to: manifest, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: manifest)

        #expect(try ClusterCreate.snapshotCNIManifest(at: link.path) == "kind: ConfigMap\n")
    }

    @Test func validationRejectsMissingManifest() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + "-missing.yaml").path

        #expect(throws: ContainerizationError.self) {
            _ = try ClusterCreate.snapshotCNIManifest(at: path)
        }
    }

    @Test func validationRejectsDirectory() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: ContainerizationError.self) {
            _ = try ClusterCreate.snapshotCNIManifest(at: url.path)
        }
    }

    @Test func validationRejectsNonUTF8Manifest() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".yaml")
        try Data([0xff, 0xfe]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: ContainerizationError.self) {
            _ = try ClusterCreate.snapshotCNIManifest(at: url.path)
        }
    }

    @Test func validationReportsDescriptorInspectionFailure() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".yaml")
        try "kind: ConfigMap\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: ContainerizationError.self) {
            _ = try ClusterCreate.snapshotCNIManifest(
                at: url.path,
                inspect: { _, _ in
                    errno = EIO
                    return -1
                }
            )
        }
    }

    @Test func validationReportsDescriptorReadFailure() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".yaml")
        try "kind: ConfigMap\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: ContainerizationError.self) {
            _ = try ClusterCreate.snapshotCNIManifest(
                at: url.path,
                read: { _ in throw CocoaError(.fileReadCorruptFile) }
            )
        }
    }

    @Test func validationRejectsUnreadableManifest() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".yaml")
        try "kind: ConfigMap\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }

        #expect(throws: ContainerizationError.self) {
            _ = try ClusterCreate.snapshotCNIManifest(at: url.path)
        }
    }

    @Test func validationRejectsFIFOWithoutBlocking() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".fifo")
        #expect(mkfifo(url.path, 0o600) == 0)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: ContainerizationError.self) {
            _ = try ClusterCreate.snapshotCNIManifest(at: url.path)
        }
    }

    @Test func snapshotDoesNotChangeWhenSourceIsReplaced() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".yaml")
        try "kind: ConfigMap\nmetadata:\n  name: original\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let snapshot = try ClusterCreate.snapshotCNIManifest(at: url.path)
        try "kind: ConfigMap\nmetadata:\n  name: replacement\n".write(to: url, atomically: true, encoding: .utf8)

        #expect(snapshot?.contains("name: original") == true)
        #expect(snapshot?.contains("name: replacement") == false)
    }

    @Test func runRejectsMissingManifestBeforeProvisioning() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + "-missing.yaml").path
        let command = try ClusterCreate.parse(["--cni", path])

        // Calling a library command twice must not bootstrap process-wide logging twice.
        for _ in 0..<2 {
            await #expect(throws: ContainerizationError.self) {
                try await command.run()
            }
        }
    }
}

// MARK: - ClusterBootstrapper.resolveCNIManifest

@Suite("ClusterBootstrapper.resolveCNIManifest")
struct ResolveCNIManifestTests {
    private let log = Logger(label: "test")

    @Test func customManifestIsReturnedWithoutAnotherRead() async throws {
        let contents = "kind: DaemonSet\nmetadata:\n  name: my-custom-cni\n"

        let result = try await ClusterBootstrapper.resolveCNIManifest(customManifest: contents, log: log)
        #expect(result == contents)
    }

    @Test func defaultManifestRequiresAnInstalledK8sPlugin() async {
        await #expect(throws: ContainerizationError.self) {
            _ = try await ClusterBootstrapper.resolveCNIManifest(customManifest: nil, log: log)
        }
    }
}

// MARK: - ClusterBootstrapper.cniApplyInvocation

@Suite("ClusterBootstrapper.cniApplyInvocation")
struct CNIApplyInvocationTests {
    @Test func streamsLargeManifestWithoutAddingItToArguments() throws {
        let marker = "cni-payload-marker"
        let manifest = String(repeating: "# \(marker)\n", count: 20_000)

        let invocation = ClusterBootstrapper.cniApplyInvocation(manifest: manifest)

        #expect(invocation.executable == "/bin/kubectl")
        #expect(invocation.arguments == ["--kubeconfig", "/etc/kubernetes/admin.conf", "apply", "-f", "-"])
        #expect(!invocation.arguments.contains(where: { $0.contains(marker) }))
        #expect(String(data: invocation.standardInput, encoding: .utf8) == manifest)
    }
}

// MARK: - ClusterBootstrapper standard input staging

@Suite("ClusterBootstrapper standard input staging")
struct StandardInputStagingTests {
    @Test func nilInputNeedsNoFile() throws {
        let staged = try ClusterHelper.stageStandardInput(nil)
        defer { staged.cleanup() }

        #expect(staged.handle == nil)
        #expect(staged.url == nil)
    }

    @Test func dataIsStagedPrivatelyAndRemoved() throws {
        let payload = Data("manifest payload".utf8)
        let staged = try ClusterHelper.stageStandardInput(payload)
        let url = try #require(staged.url)
        let handle = try #require(staged.handle)

        #expect(FileManager.default.fileExists(atPath: url.path))
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
        #expect(handle.readDataToEndOfFile() == payload)

        staged.cleanup()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func creationFailureIsReported() throws {
        #expect(throws: ContainerizationError.self) {
            _ = try ClusterHelper.stageStandardInput(Data("manifest payload".utf8)) { _, _ in
                false
            }
        }
    }

    @Test func openFailureRemovesTheStagedFile() throws {
        var stagedPath: String?

        #expect(throws: CocoaError.self) {
            _ = try ClusterHelper.stageStandardInput(
                Data("manifest payload".utf8),
                createFile: { path, contents in
                    stagedPath = path
                    return FileManager.default.createFile(atPath: path, contents: contents)
                },
                openFile: { _ in
                    throw CocoaError(.fileReadNoSuchFile)
                }
            )
        }

        let path = try #require(stagedPath)
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}

// MARK: - ClusterBootstrapper.applyCNIManifest

@Suite("ClusterBootstrapper.applyCNIManifest")
struct ApplyCNIManifestTests {
    private let log = Logger(label: "test")

    @Test func customManifestIsStreamedToKubectl() async throws {
        let manifest = "kind: DaemonSet\nmetadata:\n  name: custom-cni\n"

        let recorder = CNIInvocationRecorder()
        try await ClusterBootstrapper.applyCNIManifest(
            nodeID: "test-node",
            manifest: manifest,
            client: ContainerClient(),
            log: log
        ) { containerID, executable, arguments, _, standardInput in
            await recorder.record(
                containerID: containerID,
                executable: executable,
                arguments: arguments,
                standardInput: standardInput
            )
            return (0, "configured")
        }

        let invocation = await recorder.invocation
        #expect(invocation?.containerID == "test-node")
        #expect(invocation?.executable == "/bin/kubectl")
        #expect(invocation?.arguments == ["--kubeconfig", "/etc/kubernetes/admin.conf", "apply", "-f", "-"])
        #expect(invocation?.standardInput == Data(manifest.utf8))
    }

    @Test func kubectlFailureIsReported() async throws {
        await #expect(throws: ContainerizationError.self) {
            try await ClusterBootstrapper.applyCNIManifest(
                nodeID: "test-node",
                manifest: "kind: DaemonSet\n",
                client: ContainerClient(),
                log: log
            ) { _, _, _, _, _ in
                (17, "kubectl rejected manifest")
            }
        }
    }
}

private actor CNIInvocationRecorder {
    struct Invocation {
        let containerID: String
        let executable: String
        let arguments: [String]
        let standardInput: Data
    }

    private(set) var invocation: Invocation?

    func record(containerID: String, executable: String, arguments: [String], standardInput: Data) {
        invocation = Invocation(
            containerID: containerID,
            executable: executable,
            arguments: arguments,
            standardInput: standardInput
        )
    }
}
