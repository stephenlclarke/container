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

import ContainerResource
import ContainerXPC
import Containerization
import ContainerizationError
import ContainerizationOS
import Foundation
import Logging

public struct ContainersHarness: Sendable {
    let log: Logging.Logger
    let service: ContainersService

    public init(service: ContainersService, log: Logging.Logger) {
        self.log = log
        self.service = service
    }

    private static func processIsClientAttached(stdio: [FileHandle?]) -> Bool {
        stdio.dropFirst().contains { $0 != nil }
    }

    @Sendable
    public func list(_ message: XPCMessage) async throws -> XPCMessage {
        var filters = ContainerListFilters.all
        if let filterData = message.dataNoCopy(key: .listFilters) {
            filters = try JSONDecoder().decode(ContainerListFilters.self, from: filterData)
        }
        let containers = try await service.list(filters: filters)
        let data = try JSONEncoder().encode(containers)

        let reply = message.reply()
        reply.set(key: .containers, value: data)
        return reply
    }

    @Sendable
    public func bootstrap(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        guard ManagedContainer.nameValid(id) else {
            throw ContainerizationError(.invalidArgument, message: "container ID \(id) is not a valid container ID")
        }
        let stdio = message.stdio()

        let data = message.dataNoCopy(key: .dynamicEnv)
        let env = try data.map { try JSONDecoder().decode([String: String].self, from: $0) } ?? [:]

        try await service.bootstrap(
            id: id, stdio: stdio, dynamicEnv: env,
            closeStdinOnEOF: message.bool(key: .closeStdinOnEOF)
        )
        return message.reply()
    }

    @Sendable
    public func attach(_ message: XPCMessage) async throws -> XPCMessage {
        guard let id = message.string(key: .id) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        try await service.attach(id: id, stdio: message.stdio())
        return message.reply()
    }

    @Sendable
    public func stop(_ message: XPCMessage) async throws -> XPCMessage {
        let stopOptions = try message.stopOptions()
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        try await service.stop(id: id, options: stopOptions)
        return message.reply()
    }

    @Sendable
    public func restart(_ message: XPCMessage) async throws -> XPCMessage {
        let stopOptions = try message.stopOptions()
        guard let id = message.string(key: .id) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        try await service.restartDockerContainer(
            id: id,
            timeoutSeconds: stopOptions.timeoutInSeconds,
            signal: stopOptions.signal
        )
        return message.reply()
    }

    @Sendable
    public func pause(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        try await service.pause(id: id)
        return message.reply()
    }

    @Sendable
    public func unpause(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        try await service.unpause(id: id)
        return message.reply()
    }

    @Sendable
    public func setMemoryTarget(_ message: XPCMessage) async throws -> XPCMessage {
        guard let id = message.string(key: .id) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let memoryInBytes = message.uint64(key: .memoryTargetInBytes)
        try await service.setMemoryTarget(id: id, memoryInBytes: memoryInBytes)
        return message.reply()
    }

    @Sendable
    public func lifecycle(_ message: XPCMessage) async throws -> XPCMessage {
        guard let id = message.string(key: .id) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let record = try await service.lifecycleRecord(id: id)
        let reply = message.reply()
        reply.set(key: .lifecycleRecord, value: try JSONEncoder().encode(record))
        return reply
    }

    @Sendable
    public func lifecycleList(_ message: XPCMessage) async throws -> XPCMessage {
        let records = await service.lifecycleRecordsForAPI()
            .sorted { $0.containerID.utf8.lexicographicallyPrecedes($1.containerID.utf8) }
        let reply = message.reply()
        reply.set(key: .lifecycleRecords, value: try JSONEncoder().encode(records))
        return reply
    }

    @Sendable
    public func lifecycleViewList(_ message: XPCMessage) async throws -> XPCMessage {
        var filters = ContainerListFilters.all
        if let filterData = message.dataNoCopy(key: .listFilters) {
            filters = try JSONDecoder().decode(ContainerListFilters.self, from: filterData)
        }
        let views = try await service.lifecycleViewsForAPI(filters: filters)
            .sorted {
                $0.lifecycle.containerID.utf8.lexicographicallyPrecedes(
                    $1.lifecycle.containerID.utf8
                )
            }
        let reply = message.reply()
        reply.set(key: .lifecycleViews, value: try JSONEncoder().encode(views))
        return reply
    }

    @Sendable
    public func dial(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }

        let port = message.uint64(key: .port)
        let fh = try await service.dial(id: id, port: UInt32(port))
        let reply = message.reply()
        reply.setFileHandle(fh)

        return reply
    }

    @Sendable
    public func wait(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let processID = message.string(key: .processIdentifier)
        guard let processID else {
            throw ContainerizationError(
                .invalidArgument,
                message: "process ID cannot be empty"
            )
        }

        let exitStatus = try await service.wait(id: id, processID: processID)
        let reply = message.reply()
        reply.set(key: .exitCode, value: Int64(exitStatus.exitCode))
        reply.set(key: .exitedAt, value: exitStatus.exitedAt)
        return reply
    }

    @Sendable
    public func resize(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let processID = message.string(key: .processIdentifier)
        guard let processID else {
            throw ContainerizationError(
                .invalidArgument,
                message: "process ID cannot be empty"
            )
        }

        let width = message.uint64(key: .width)
        let height = message.uint64(key: .height)
        try await service.resize(
            id: id,
            processID: processID,
            size: Terminal.Size(width: UInt16(width), height: UInt16(height))
        )

        return message.reply()
    }

    @Sendable
    public func kill(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let processID = message.string(key: .processIdentifier)
        guard let processID else {
            throw ContainerizationError(
                .invalidArgument,
                message: "process ID cannot be empty"
            )
        }
        try await service.kill(
            id: id,
            processID: processID,
            signal: try message.signal()
        )
        return message.reply()
    }

    @Sendable
    public func create(_ message: XPCMessage) async throws -> XPCMessage {
        let data = message.dataNoCopy(key: .containerConfig)
        guard let data else {
            throw ContainerizationError(
                .invalidArgument,
                message: "container configuration cannot be empty"
            )
        }
        let kdata = message.dataNoCopy(key: .kernel)
        guard let kdata else {
            throw ContainerizationError(
                .invalidArgument,
                message: "kernel cannot be empty"
            )
        }
        let odata = message.dataNoCopy(key: .containerOptions)
        var options: ContainerCreateOptions = .default
        if let odata {
            options = try JSONDecoder().decode(ContainerCreateOptions.self, from: odata)
        }
        let config = try JSONDecoder().decode(ContainerConfiguration.self, from: data)
        guard ManagedContainer.nameValid(config.id) else {
            throw ContainerizationError(.invalidArgument, message: "container ID \(config.id) is not a valid container ID")
        }
        let kernel = try JSONDecoder().decode(Kernel.self, from: kdata)

        let initImage = message.string(key: .initImage)
        let runtimeData = message.dataNoCopy(key: .runtimeData)
        let loggingRequest = try Self.loggingRequest(from: message)

        try await service.create(
            configuration: config,
            loggingRequest: loggingRequest,
            kernel: kernel,
            options: options,
            initImage: initImage,
            runtimeData: runtimeData
        )
        return message.reply()
    }

    static func loggingRequest(from message: XPCMessage) throws -> ContainerLogRequest? {
        guard let loggingData = message.dataNoCopy(key: .containerLogRequest) else {
            return nil
        }
        guard loggingData.count <= ContainerLogRequestResolver.maximumEncodedRequestBytes else {
            throw ContainerizationError(
                .invalidArgument,
                message: "logging request exceeds the encoded byte limit"
            )
        }
        do {
            return try JSONDecoder().decode(ContainerLogRequest.self, from: loggingData)
        } catch {
            throw ContainerizationError(
                .invalidArgument,
                message: "logging request is not a valid versioned request"
            )
        }
    }

    @Sendable
    public func createProcess(_ message: XPCMessage, _ session: XPCServerSession) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let processID = message.string(key: .processIdentifier)
        guard let processID else {
            throw ContainerizationError(
                .invalidArgument,
                message: "process ID cannot be empty"
            )
        }
        let config = try message.processConfig()
        let stdio = message.stdio()

        try await service.createProcess(
            id: id,
            processID: processID,
            config: config,
            stdio: stdio
        )

        if Self.processIsClientAttached(stdio: stdio) {
            await session.onDisconnect { [service, log] in
                do {
                    try await service.kill(id: id, processID: processID, signal: "SIGKILL")
                } catch {
                    log.debug(
                        "process cleanup after client disconnect failed",
                        metadata: [
                            "id": "\(id)",
                            "processID": "\(processID)",
                            "error": "\(error)",
                        ]
                    )
                }
            }
        }

        return message.reply()
    }

    @Sendable
    public func startProcess(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let processID = message.string(key: .processIdentifier)
        guard let processID else {
            throw ContainerizationError(
                .invalidArgument,
                message: "process ID cannot be empty"
            )
        }

        try await service.startProcess(
            id: id,
            processID: processID,
        )

        return message.reply()
    }

    @Sendable
    public func delete(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(.invalidArgument, message: "id cannot be empty")
        }
        guard ManagedContainer.nameValid(id) else {
            throw ContainerizationError(.invalidArgument, message: "container ID \(id) is not a valid container ID")
        }
        let forceDelete = message.bool(key: .forceDelete)
        try await service.delete(id: id, force: forceDelete)
        return message.reply()
    }

    @Sendable
    public func diskUsage(_ message: XPCMessage) async throws -> XPCMessage {
        guard let containerId = message.string(key: .id) else {
            throw ContainerizationError(.invalidArgument, message: "id cannot be empty")
        }
        guard ManagedContainer.nameValid(containerId) else {
            throw ContainerizationError(.invalidArgument, message: "container ID \(containerId) is not a valid container ID")
        }

        let size = try await service.containerDiskUsage(id: containerId)

        let reply = message.reply()
        reply.set(key: .containerSize, value: size)
        return reply
    }

    @Sendable
    public func logs(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        guard ManagedContainer.nameValid(id) else {
            throw ContainerizationError(.invalidArgument, message: "container ID \(id) is not a valid container ID")
        }
        let options = Self.logOptions(from: message)
        let replay = Self.logReplayOptions(from: message)
        let fds = try await service.logs(id: id, options: options, replay: replay)
        let reply = message.reply()
        try reply.set(key: .logs, value: fds)
        return reply
    }

    @Sendable
    public func followLogs(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let fd = try await service.followLogs(id: id, options: Self.logOptions(from: message))
        let reply = message.reply()
        try reply.set(key: .logs, value: [fd])
        return reply
    }

    @Sendable
    public func logRecords(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let records = try await service.logRecords(
            id: id,
            options: Self.logOptions(from: message),
            replay: Self.logReplayOptions(from: message)
        )
        let reply = message.reply()
        reply.set(key: .logRecords, value: try JSONEncoder().encode(records))
        return reply
    }

    @Sendable
    public func followLogRecords(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let file = try await service.followLogRecords(id: id, options: Self.logOptions(from: message))
        let reply = message.reply()
        reply.set(key: .logRecordFile, value: file)
        return reply
    }

    @Sendable
    public func logRecordFile(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let file = try await service.logRecordFile(
            id: id,
            replay: Self.logReplayOptions(from: message)
        )
        let reply = message.reply()
        reply.set(key: .logRecordFile, value: file)
        return reply
    }

    @Sendable
    public func events(_ message: XPCMessage) async throws -> XPCMessage {
        let subscription = await service.events(options: Self.eventOptions(from: message))
        let reply = message.reply()
        reply.set(key: .containerEvent, value: subscription.fileHandle)
        return reply
    }

    static func eventOptions(from message: XPCMessage) -> ContainerEventOptions {
        let since = message.contains(key: .eventSince) ? message.date(key: .eventSince) : nil
        let until = message.contains(key: .eventUntil) ? message.date(key: .eventUntil) : nil
        return ContainerEventOptions(
            since: since,
            until: until
        )
    }

    static func logOptions(from message: XPCMessage) -> ContainerLogOptions {
        let tail = message.contains(key: .logTail) ? Int(message.int64(key: .logTail)) : nil
        let since = message.contains(key: .logSince) ? message.date(key: .logSince) : nil
        let until = message.contains(key: .logUntil) ? message.date(key: .logUntil) : nil
        return ContainerLogOptions(
            tail: tail,
            since: since,
            until: until
        )
    }

    static func logReplayOptions(from message: XPCMessage) -> ContainerLogReplayOptions {
        ContainerLogReplayOptions(
            includeRotated: message.bool(key: .logIncludeRotated)
        )
    }

    @Sendable
    public func copyIn(_ message: XPCMessage) async throws -> XPCMessage {
        guard let id = message.string(key: .id) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        guard let destinationPath = message.string(key: .destinationPath) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "destination path cannot be empty"
            )
        }
        let mode = UInt32(message.uint64(key: .fileMode))
        let createParents = message.bool(key: .createParents)
        let followSymlink = message.bool(key: .followSymlink)
        let preserveOwnership = message.bool(key: .preserveOwnership)

        if let archive = message.fileHandle(key: .copyArchive) {
            try await service.copyIn(
                id: id,
                archive: archive,
                destination: destinationPath,
                createParents: createParents,
                preserveOwnership: preserveOwnership
            )
            return message.reply()
        }

        guard let sourcePath = message.string(key: .sourcePath) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "source path cannot be empty"
            )
        }
        try await service.copyIn(
            id: id, source: sourcePath, destination: destinationPath, mode: mode, createParents: createParents, followSymlink: followSymlink, preserveOwnership: preserveOwnership)
        return message.reply()
    }

    @Sendable
    public func copyOut(_ message: XPCMessage) async throws -> XPCMessage {
        guard let id = message.string(key: .id) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        guard let sourcePath = message.string(key: .sourcePath) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "source path cannot be empty"
            )
        }
        let createParents = message.bool(key: .createParents)
        let followSymlink = message.bool(key: .followSymlink)
        let preserveOwnership = message.bool(key: .preserveOwnership)
        let copyContents = message.bool(key: .copyContents)

        if let archive = message.fileHandle(key: .copyArchive) {
            try await service.copyOut(
                id: id,
                source: sourcePath,
                archive: archive,
                followSymlink: followSymlink,
                copyContents: copyContents
            )
            return message.reply()
        }

        guard let destinationPath = message.string(key: .destinationPath) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "destination path cannot be empty"
            )
        }
        try await service.copyOut(
            id: id, source: sourcePath, destination: destinationPath, createParents: createParents, followSymlink: followSymlink, preserveOwnership: preserveOwnership)
        return message.reply()
    }

    @Sendable
    public func stats(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let stats = try await service.stats(id: id)
        let data = try JSONEncoder().encode(stats)
        let reply = message.reply()
        reply.set(key: .statistics, value: data)
        return reply
    }

    @Sendable
    public func processes(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        let processes = try await service.processes(id: id)
        let data = try JSONEncoder().encode(processes)
        let reply = message.reply()
        reply.set(key: .processes, value: data)
        return reply
    }

    @Sendable
    public func export(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }
        guard ManagedContainer.nameValid(id) else {
            throw ContainerizationError(.invalidArgument, message: "container ID \(id) is not a valid container ID")
        }
        let archive = message.string(key: .archive)
        guard let archive else {
            throw ContainerizationError(
                .invalidArgument,
                message: "archive cannot be empty"
            )
        }
        let live = message.bool(key: .live)
        let noFreeze = message.bool(key: .noFreeze)
        let archiveUrl = URL(fileURLWithPath: archive)

        try await service.exportRootfs(id: id, archive: archiveUrl, live: live, noFreeze: noFreeze)
        return message.reply()
    }

    @Sendable
    public func clean(_ message: XPCMessage) async throws -> XPCMessage {
        let id = message.string(key: .id)
        guard let id else {
            throw ContainerizationError(
                .invalidArgument,
                message: "id cannot be empty"
            )
        }

        try await service.clean(id: id)
        return message.reply()
    }
}
