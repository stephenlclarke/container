//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the container project authors.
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

import ContainerEngineWire
import ContainerResource
import Containerization
import ContainerizationError
import ContainerizationOS
import Foundation
import Testing

@testable import ContainerAPIService

struct ContainerDockerExecControllerTests {
    @Test func streamsBothOutputsAndPreservesDockerJSON() async throws {
        let runtime = ExecRuntime()
        let controller = try ContainerDockerExecController(runtime: runtime, fallback: ExecFallback())
        let id = try await create(
            controller,
            body: """
                {"Cmd":["/bin/echo","hello"],"AttachStdin":true,"AttachStdout":true,"AttachStderr":true,
                 "Env":["MODE=updated","REMOVE"],"WorkingDir":"/work","User":"1000:1000","Privileged":true}
                """)
        let created = try json(await request(controller, .get, "/exec/\(id)/json"))
        #expect(created["ID"] as? String == id)
        #expect(created["ContainerID"] as? String == "docker-id")
        #expect(created["Running"] as? Bool == false)
        #expect(created["ExitCode"] == nil)
        #expect(created["OpenStdin"] as? Bool == true)
        #expect(created["OpenStdout"] as? Bool == true)
        #expect(created["OpenStderr"] as? Bool == true)
        #expect(created["DetachKeys"] as? String == "EBE=")
        let process = try #require(created["ProcessConfig"] as? [String: Any])
        #expect(process["entrypoint"] as? String == "/bin/echo")
        #expect(process["arguments"] as? [String] == ["hello"])
        #expect(process["tty"] as? Bool == false)

        let response = await request(controller, .post, "/exec/\(id)/start", body: "{}")
        let session = try hijack(response, terminal: false)
        #expect(response.headers["Content-Type"] == "application/vnd.docker.multiplexed-stream")
        try await session.closeStandardInput()
        var frames: [DockerStreamFrame] = []
        for try await frame in session.frames { frames.append(frame) }
        #expect(frames.contains(.init(channel: .standardOutput, data: Data("out".utf8))))
        #expect(frames.contains(.init(channel: .standardError, data: Data("err".utf8))))
        #expect(try await session.wait() == 37)

        let recorded = try #require(await runtime.process)
        #expect(recorded.workingDirectory == "/work")
        #expect(recorded.user.description == "1000:1000")
        #expect(recorded.privileged)
        #expect(recorded.environment == ["MODE=updated"])
        #expect(recorded.supplementalGroups.isEmpty)
        #expect(await runtime.startedGeneration == ExecRuntime.generation)
        let exited = try json(await request(controller, .get, "/exec/\(id)/json"))
        #expect(exited["ExitCode"] as? Int == 37)
        #expect(exited["Running"] as? Bool == false)
        #expect(await request(controller, .post, "/exec/\(id)/start", body: "{}").status == 409)
    }

    @Test func terminalUsesRawStreamAndResizesOnlyWhileRunning() async throws {
        let runtime = ExecRuntime(held: true)
        let controller = try ContainerDockerExecController(runtime: runtime, fallback: ExecFallback())
        let id = try await create(
            controller, body: #"{"Cmd":["sh"],"Tty":true,"AttachStderr":true,"ConsoleSize":[21,70]}"#)
        #expect(await request(controller, .post, "/exec/\(id)/resize?h=21&w=70").status == 409)
        #expect(await request(controller, .post, "/exec/\(id)/start", body: #"{"Tty":false}"#).status == 400)
        #expect(await request(controller, .post, "/exec/\(id)/start", body: #"{"ConsoleSize":[21]}"#).status == 400)
        let response = await controller.respond(
            to: try DockerHTTPRequest(
                method: .post, target: "/v1.53/exec/\(id)/start", uniqueHeaders: ["Upgrade": "tcp"], body: Data("{}".utf8)))
        let session = try hijack(response, terminal: true)
        #expect(response.headers["Content-Type"] == "application/vnd.docker.raw-stream")
        #expect(response.headers["Connection"] == "Upgrade")
        #expect(response.headers["Upgrade"] == "tcp")
        let running = try json(await request(controller, .get, "/exec/\(id)/json"))
        #expect(running["Running"] as? Bool == true)
        #expect(await request(controller, .post, "/exec/\(id)/resize?h=0&w=91").status == 400)
        #expect(await request(controller, .post, "/exec/\(id)/resize?h=35&w=91").status == 200)
        #expect(await runtime.resizeDimensions == [[70, 21], [91, 35]])
        await runtime.finish()
        #expect(try await session.wait() == 37)
        #expect(await request(controller, .post, "/exec/\(id)/resize?h=35&w=91").status == 409)
    }

    @Test func detachedStartDoesNotAttachIO() async throws {
        let runtime = ExecRuntime()
        let controller = try ContainerDockerExecController(runtime: runtime, fallback: ExecFallback())
        let id = try await create(
            controller, body: #"{"Cmd":["true"],"AttachStdin":true,"AttachStdout":true,"AttachStderr":true}"#)
        let response = await request(controller, .post, "/exec/\(id)/start", body: #"{"Detach":true,"ConsoleSize":[0,0]}"#)
        #expect(response.status == 200)
        #expect(await runtime.attachedDescriptors == [false, false, false])
    }

    @Test func invalidRequestsAndNativeErrorsHaveDockerStatuses() async throws {
        let runtime = ExecRuntime()
        let controller = try ContainerDockerExecController(runtime: runtime, fallback: ExecFallback())
        #expect(await request(controller, .get, "/version").status == 204)
        #expect(await request(controller, .get, "/exec/unknown/json").status == 404)
        #expect(await request(controller, .post, "/containers/demo/exec", body: "bad JSON").status == 400)
        #expect(await request(controller, .post, "/containers/demo/exec", body: String(repeating: " ", count: 65537)).status == 400)
        #expect(await request(controller, .post, "/containers/demo/exec", body: #"{"Cmd":[""]}"#).status == 400)
        let keys = await request(
            controller, .post, "/containers/demo/exec", body: #"{"Cmd":["true"],"AttachStdin":true,"DetachKeys":"invalid"}"#)
        #expect(keys.status == 400)
        #expect(try json(keys)["message"] as? String == "invalid detach keys")
        let missing = await request(controller, .post, "/containers/missing/exec", body: #"{"Cmd":["true"]}"#)
        #expect(missing.status == 404)
        let stopped = await request(controller, .post, "/containers/stopped/exec", body: #"{"Cmd":["true"]}"#)
        #expect(stopped.status == 409)

        let id = try await create(controller, body: #"{"Cmd":["true"],"AttachStdin":true,"AttachStdout":true,"AttachStderr":true}"#)
        await runtime.failStart(with: ContainerizationError(.invalidState, message: "replaced generation"))
        let start = await request(controller, .post, "/exec/\(id)/start", body: "{}")
        #expect(start.status == 409)
        #expect(try json(start)["message"] as? String == "replaced generation")
        #expect(try json(await request(controller, .get, "/exec/\(id)/json"))["Running"] as? Bool == false)
    }

    private func create(_ controller: ContainerDockerExecController, body: String) async throws -> String {
        let response = await request(controller, .post, "/containers/demo/exec", body: body)
        try #require(response.status == 201)
        return try #require(json(response)["Id"] as? String)
    }

    private func request(
        _ controller: ContainerDockerExecController, _ method: DockerHTTPMethod, _ target: String, body: String = ""
    ) async -> DockerHTTPResponse {
        await controller.respond(to: DockerHTTPRequest(method: method, target: "/v1.53" + target, body: Data(body.utf8)))
    }

    private func json(_ response: DockerHTTPResponse) throws -> [String: Any] {
        guard case .bytes(let data) = response.body else { throw TestFailure.unexpectedResponse }
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func hijack(_ response: DockerHTTPResponse, terminal: Bool) throws -> any DockerHijackSession {
        guard case .hijack(let session, let actualTerminal) = response.body else { throw TestFailure.unexpectedResponse }
        #expect(response.status == 200)
        #expect(actualTerminal == terminal)
        return session
    }

    private enum TestFailure: Error { case unexpectedResponse }
}

private struct ExecFallback: DockerHTTPResponder {
    func respond(to request: DockerHTTPRequest) async -> DockerHTTPResponse { .empty(status: 204) }
}

private actor ExecRuntime: DockerExecRuntime {
    static let generation = Date(timeIntervalSince1970: 100)
    private(set) var process: ProcessConfiguration?
    private(set) var startedGeneration: Date?
    private(set) var attachedDescriptors: [Bool] = []
    private(set) var resizeDimensions: [[UInt16]] = []
    private var startFailure: ContainerizationError?
    private var held: Bool
    private var completion: CheckedContinuation<Void, Never>?

    init(held: Bool = false) { self.held = held }

    func resolveDockerContainerIdentifier(_ identifier: String) throws -> String {
        if identifier == "missing" { throw ContainerizationError(.notFound, message: "missing container") }
        return identifier
    }

    func engineAttachmentInspection(containerID: String) -> ContainerEngineAttachmentInspection {
        let image = ImageDescription(
            reference: "alpine:3.20",
            descriptor: .init(
                mediaType: "application/vnd.oci.image.manifest.v1+json", digest: "sha256:" + String(repeating: "0", count: 64), size: 0))
        let process = ProcessConfiguration(
            executable: "sh", arguments: [], environment: ["MODE=old", "REMOVE=1"], workingDirectory: "/",
            terminal: false, user: .id(uid: 0, gid: 0), supplementalGroups: [50], rlimits: [])
        var configuration = ContainerConfiguration(id: containerID, image: image, process: process)
        configuration.dockerID = "docker-id"
        let snapshot = ContainerSnapshot(
            configuration: configuration, status: containerID == "stopped" ? .stopped : .running,
            networks: [], startedDate: Self.generation)
        return ContainerEngineAttachmentInspection(snapshot: snapshot, terminal: false, restarting: false)
    }

    func startDockerExec(id: String, startedAt: Date, processID: String, config: ProcessConfiguration, stdio: [FileHandle?]) throws {
        if let startFailure { throw startFailure }
        process = config
        startedGeneration = startedAt
        attachedDescriptors = stdio.map { $0 != nil }
        try stdio[1]?.write(contentsOf: Data("out".utf8))
        try stdio[2]?.write(contentsOf: Data("err".utf8))
    }

    func resize(id: String, processID: String, size: Terminal.Size) {
        resizeDimensions.append([size.width, size.height])
    }

    func wait(id: String, processID: String) async -> Containerization.ExitStatus {
        if held { await withCheckedContinuation { completion = $0 } }
        return .init(exitCode: 37)
    }

    func finish() {
        held = false
        completion?.resume()
        completion = nil
    }

    func failStart(with error: ContainerizationError) { startFailure = error }
}
