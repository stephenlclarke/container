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

import ContainerAPIClient
import ContainerEngineRouter
import ContainerEngineWire
import ContainerResource
import Containerization
import ContainerizationError
import ContainerizationOS
import Foundation

protocol DockerExecRuntime: Sendable {
    func resolveDockerContainerIdentifier(_ identifier: String) async throws -> String
    func engineAttachmentInspection(containerID: String) async throws -> ContainerEngineAttachmentInspection
    func startDockerExec(
        id: String, startedAt: Date, processID: String, config: ProcessConfiguration, stdio: [FileHandle?]
    ) async throws
    func resize(id: String, processID: String, size: Terminal.Size) async throws
    func wait(id: String, processID: String) async throws -> ExitStatus
}

extension ContainersService: DockerExecRuntime {}

/// Adapts Docker exec handles to the native authority's process lifecycle.
/// Exec handles are transient and cannot be started in another container generation.
public actor ContainerDockerExecController: DockerHTTPResponder {
    public static let routeIdentifiers: Set<String> = ["ContainerExec", "ExecStart", "ExecInspect", "ExecResize"]
    private static let capacity = 1024
    private static let retention: Duration = .seconds(3600)
    private let containers: any DockerExecRuntime
    private let fallback: any DockerHTTPResponder
    private let ledger: DockerRouteLedger
    private var records: [String: Record] = [:]

    public init(containers: ContainersService, fallback: any DockerHTTPResponder) throws {
        try self.init(runtime: containers, fallback: fallback)
    }

    init(runtime: any DockerExecRuntime, fallback: any DockerHTTPResponder) throws {
        self.containers = runtime
        self.fallback = fallback
        self.ledger = try DockerEngineAPIRouteLedger.make(implementedRouteIdentifiers: Self.routeIdentifiers)
    }

    public func respond(to request: DockerHTTPRequest) async -> DockerHTTPResponse {
        guard let route = try? ledger.match(request),
            Self.routeIdentifiers.contains(route.metadata.identifier),
            let id = route.parameters["id"]
        else {
            return await fallback.respond(to: request)
        }
        do {
            switch route.metadata.identifier {
            case "ContainerExec":
                return try await create(container: id, request: decode(ExecCreate.self, from: request.body))
            case "ExecStart":
                return try await start(id: id, request: decode(ExecStart.self, from: request.body), http: request)
            case "ExecInspect":
                return try inspect(id: id)
            case "ExecResize":
                return try await resize(id: id, target: route.target)
            default:
                return await fallback.respond(to: request)
            }
        } catch let failure as ExecFailure {
            return Self.error(status: failure.status, message: failure.message)
        } catch let error as ContainerizationError {
            switch error.code {
            case .notFound:
                return Self.error(status: 404, message: error.message)
            case .invalidArgument:
                return Self.error(status: 400, message: error.message)
            case .invalidState:
                return Self.error(status: 409, message: error.message)
            default:
                return Self.error(status: 500, message: "container exec operation failed")
            }
        } catch {
            return Self.error(status: 500, message: "container exec operation failed")
        }
    }

    private func create(container: String, request: ExecCreate) async throws -> DockerHTTPResponse {
        guard let command = request.command, let executable = command.first, !executable.isEmpty else {
            throw ExecFailure(status: 400, message: "no command specified")
        }
        let nativeID = try await containers.resolveDockerContainerIdentifier(container)
        let snapshot = try await containers.engineAttachmentInspection(containerID: nativeID).snapshot
        guard snapshot.status == .running, let startedAt = snapshot.startedDate else {
            throw ExecFailure(status: 409, message: "container is stopped or paused")
        }
        let terminal = request.tty ?? false
        let detachKeys = request.detachKeys.flatMap { $0.isEmpty ? nil : $0 } ?? "ctrl-p,ctrl-q"
        let detachBytes: [UInt8]?
        do {
            detachBytes = request.attachStdin == true ? try DetachKeySequence(detachKeys).bytes : nil
        } catch {
            throw ExecFailure(status: 400, message: "invalid detach keys")
        }
        var process = snapshot.configuration.initProcess
        process.executable = executable
        process.arguments = Array(command.dropFirst())
        process.terminal = terminal
        process.privileged = request.privileged ?? false
        process.environment = Self.mergeEnvironment(process.environment, request.environment ?? [])
        if let directory = request.workingDirectory, !directory.isEmpty {
            process.workingDirectory = directory
        }
        if let user = request.user, !user.isEmpty {
            process.user = .raw(userString: user)
            process.supplementalGroups = []
            process.supplementalGroupNames = []
        }
        let now = ContinuousClock.now
        records = records.filter { _, record in
            record.state == .running || record.updatedAt.duration(to: now) < Self.retention
        }
        if records.count >= Self.capacity,
            let oldest = records.filter({ $0.value.state == .exited }).min(by: { $0.value.updatedAt < $1.value.updatedAt })
        {
            records.removeValue(forKey: oldest.key)
        }
        guard records.count < Self.capacity else {
            throw ExecFailure(status: 503, message: "too many exec instances")
        }
        let id = UUID().uuidString.lowercased()
        records[id] = Record(
            nativeID: nativeID, containerID: snapshot.configuration.dockerID ?? nativeID,
            startedAt: startedAt, process: process, options: request, detachBytes: detachBytes
        )
        return try .json(ExecID(id: id), status: 201)
    }

    private func start(id: String, request: ExecStart, http: DockerHTTPRequest) async throws -> DockerHTTPResponse {
        let record = try lookup(id)
        guard record.state == .created else {
            throw ExecFailure(status: 409, message: "exec instance has already started")
        }
        if let requestedTerminal = request.tty, requestedTerminal != record.process.terminal {
            throw ExecFailure(status: 400, message: "exec Tty must match the create request")
        }
        let size = try Self.consoleSize(request.consoleSize ?? record.options.consoleSize)
        let detached = request.detach ?? false
        let terminal = record.process.terminal
        let input = !detached && record.options.attachStdin == true ? Pipe() : nil
        let stdout =
            !detached && (record.options.attachStdout == true || (terminal && record.options.attachStderr == true))
            ? Pipe() : nil
        let stderr = !detached && !terminal && record.options.attachStderr == true ? Pipe() : nil
        let serviceHandles = [input?.fileHandleForReading, stdout?.fileHandleForWriting, stderr?.fileHandleForWriting]
        defer { for handle in serviceHandles.compactMap({ $0 }) { try? handle.close() } }

        records[id]?.state = .running
        do {
            try await containers.startDockerExec(
                id: record.nativeID, startedAt: record.startedAt, processID: id, config: record.process,
                stdio: serviceHandles
            )
        } catch {
            try? input?.fileHandleForWriting.close()
            try? stdout?.fileHandleForReading.close()
            try? stderr?.fileHandleForReading.close()
            complete(id: id, code: nil)
            throw error
        }
        if terminal, let size {
            // A short-lived command can exit before the initial resize.
            try? await containers.resize(id: record.nativeID, processID: id, size: size)
        }
        let nativeID = record.nativeID
        let completion = Task { [containers, weak self] in
            do {
                let result = try await containers.wait(id: nativeID, processID: id).exitCode
                await self?.complete(id: id, code: result)
                return result
            } catch {
                await self?.complete(id: id, code: nil)
                throw error
            }
        }
        if detached {
            return .empty(status: 200)
        }
        var outputs: [(DockerStreamChannel, FileHandle)] = []
        if let stdout { outputs.append((.standardOutput, stdout.fileHandleForReading)) }
        if let stderr { outputs.append((.standardError, stderr.fileHandleForReading)) }
        let session = ContainerDockerAttachSession(
            input: input?.fileHandleForWriting, runtimeOutputs: outputs, logReader: nil,
            detachKeySequence: record.detachBytes, waitForProcess: true,
            processWait: { try await completion.value },
            onDetach: {
                // The exec instance stays alive after its client detaches.
            }
        )
        await session.start()
        var headers = ["Content-Type": terminal ? "application/vnd.docker.raw-stream" : "application/vnd.docker.multiplexed-stream"]
        if !http.headerValues("Upgrade").isEmpty {
            headers["Connection"] = "Upgrade"
            headers["Upgrade"] = "tcp"
        }
        return DockerHTTPResponse(status: 200, headers: headers, body: .hijack(session, terminal: terminal))
    }

    private func inspect(id: String) throws -> DockerHTTPResponse {
        let record = try lookup(id)
        return try .json(
            ExecInspect(
                id: id, containerID: record.containerID, running: record.state == .running, exitCode: record.exitCode,
                openStdin: record.options.attachStdin ?? false, openStdout: record.options.attachStdout ?? false,
                openStderr: record.options.attachStderr ?? false, detachKeys: record.detachBytes.map { Data($0) },
                processConfig: ExecProcess(
                    entrypoint: record.process.executable, arguments: record.process.arguments,
                    user: record.process.user.description, tty: record.process.terminal
                )
            ))
    }

    private func resize(id: String, target: DockerRequestTarget) async throws -> DockerHTTPResponse {
        let record = try lookup(id)
        guard let height = target.first("h").flatMap(UInt16.init),
            let width = target.first("w").flatMap(UInt16.init), height > 0, width > 0
        else {
            throw ExecFailure(status: 400, message: "invalid exec terminal size")
        }
        guard record.state == .running, record.process.terminal else {
            throw ExecFailure(status: 409, message: "exec terminal is not running")
        }
        try await containers.resize(id: record.nativeID, processID: id, size: Terminal.Size(width: width, height: height))
        return .empty(status: 200)
    }

    private func lookup(_ id: String) throws -> Record {
        guard let record = records[id] else {
            throw ExecFailure(status: 404, message: "No such exec instance: \(id)")
        }
        return record
    }

    private func complete(id: String, code: Int32?) {
        records[id]?.state = .exited
        records[id]?.exitCode = code
        records[id]?.updatedAt = .now
    }

    static func mergeEnvironment(_ inherited: [String], _ overrides: [String]) -> [String] {
        var values: [String: String] = [:]
        for entry in inherited + overrides {
            if let separator = entry.firstIndex(of: "=") {
                values[String(entry[..<separator])] = entry
            } else {
                // Bare names unset a guest variable; never look up the host environment.
                values.removeValue(forKey: entry)
            }
        }
        return values.values.sorted()
    }

    private static func consoleSize(_ size: [UInt16]?) throws -> Terminal.Size? {
        guard let size else { return nil }
        guard size.count == 2 else { throw ExecFailure(status: 400, message: "invalid exec console size") }
        return size[0] == 0 || size[1] == 0 ? nil : Terminal.Size(width: size[1], height: size[0])
    }

    private func decode<T: Decodable>(_ type: T.Type, from body: Data) throws -> T {
        guard body.count <= 65536 else { throw ExecFailure(status: 400, message: "exec request is too large") }
        guard let value = try? JSONDecoder().decode(type, from: body) else {
            throw ExecFailure(status: 400, message: "invalid exec request")
        }
        return value
    }

    private static func error(status: Int, message: String) -> DockerHTTPResponse {
        (try? .json(DockerErrorEnvelope(message: message), status: status)) ?? .empty(status: status)
    }

    private struct Record {
        enum State { case created, running, exited }
        let nativeID: String
        let containerID: String
        let startedAt: Date
        let process: ProcessConfiguration
        let options: ExecCreate
        let detachBytes: [UInt8]?
        var state: State = .created
        var exitCode: Int32?
        var updatedAt = ContinuousClock.now
    }
}

private struct ExecFailure: Error {
    let status: Int
    let message: String
}

private struct ExecCreate: Decodable {
    let attachStdin: Bool?
    let attachStdout: Bool?
    let attachStderr: Bool?
    let tty: Bool?
    let privileged: Bool?
    let detachKeys: String?
    let user: String?
    let workingDirectory: String?
    let command: [String]?
    let environment: [String]?
    let consoleSize: [UInt16]?

    private enum CodingKeys: String, CodingKey {
        case attachStdin = "AttachStdin"
        case attachStdout = "AttachStdout"
        case attachStderr = "AttachStderr"
        case tty = "Tty"
        case privileged = "Privileged"
        case detachKeys = "DetachKeys"
        case user = "User"
        case workingDirectory = "WorkingDir"
        case command = "Cmd"
        case environment = "Env"
        case consoleSize = "ConsoleSize"
    }
}

private struct ExecStart: Decodable {
    let detach: Bool?
    let tty: Bool?
    let consoleSize: [UInt16]?

    private enum CodingKeys: String, CodingKey {
        case detach = "Detach"
        case tty = "Tty"
        case consoleSize = "ConsoleSize"
    }
}

private struct ExecID: Encodable {
    let id: String

    private enum CodingKeys: String, CodingKey {
        case id = "Id"
    }
}

private struct ExecInspect: Encodable {
    let id: String
    let containerID: String
    let running: Bool
    let exitCode: Int32?
    let openStdin: Bool
    let openStdout: Bool
    let openStderr: Bool
    let detachKeys: Data?
    let processConfig: ExecProcess

    private enum CodingKeys: String, CodingKey {
        case id = "ID"
        case containerID = "ContainerID"
        case running = "Running"
        case exitCode = "ExitCode"
        case openStdin = "OpenStdin"
        case openStdout = "OpenStdout"
        case openStderr = "OpenStderr"
        case detachKeys = "DetachKeys"
        case processConfig = "ProcessConfig"
    }
}

private struct ExecProcess: Encodable {
    let entrypoint: String
    let arguments: [String]
    let user: String
    let tty: Bool
}
