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
import ContainerPersistence
import ContainerPlugin
import ContainerTestSupport
import ContainerXPC
import ContainerizationError
import Foundation
import Logging
import Synchronization
import Testing
import XPC

@testable import ContainerAPIService
@testable import ContainerRuntimeClient

private var onHostedRunner: Bool {
    let environment = ProcessInfo.processInfo.environment
    return environment["GITHUB_ACTIONS"] == "true" && environment["RUNNER_ENVIRONMENT"] == "github-hosted"
}

struct DedicatedStdinForwardingTests {
    private struct Request: Equatable, Sendable {
        let route: String?
        let stdin: Bool
        let closeNow: Bool
        let closeOnEOF: Bool
    }

    @Test(.enabled(if: onHostedRunner), arguments: [false, true])
    func rejectedBootstrapPreservesCallerInput(closeOnEOF: Bool) async throws {
        try await TemporaryStorage.withTempDir { appRoot in
            let root = URL(fileURLWithPath: appRoot.string)
            let log = Logger(label: "test.bootstrap.stdin")
            let loader = try PluginLoader(
                appRoot: root, installRoot: root, logRoot: nil, pluginDirectories: [], pluginFactories: []
            )
            let service = try await ContainersService(
                appRoot: root, pluginLoader: loader, containerSystemConfig: ContainerSystemConfig(), log: log
            )
            let harness = ContainersHarness(service: service, log: log)
            let url = root.appendingPathComponent("stdin")
            let bytes = Data([0, 10, 255])
            try bytes.write(to: url)
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            let message = XPCMessage(route: XPCRoute.containerBootstrap)
            message.set(key: .id, value: "missing")
            message.set(key: .stdin, value: input)
            if closeOnEOF {
                message.set(key: .closeStdinOnEOF, value: true)
            }

            let error = await #expect(throws: ContainerizationError.self) {
                _ = try await harness.bootstrap(message)
            }
            #expect(error?.code == .notFound)
            #expect(try input.readToEnd() == bytes)
        }
    }

    @Test(.enabled(if: onHostedRunner), .timeLimit(.minutes(1)))
    func bootstrapAndAttachPreserveDescriptorOwnership() async throws {
        let received = Mutex([Request]())
        let listener = xpc_connection_create(nil, nil)
        xpc_connection_set_event_handler(listener) { peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else {
                return
            }
            nonisolated(unsafe) let connection = peer
            xpc_connection_set_event_handler(connection) { object in
                guard xpc_get_type(object) == XPC_TYPE_DICTIONARY, let reply = xpc_dictionary_create_reply(object) else {
                    return
                }
                let message = XPCMessage(object: object)
                let request = Request(
                    route: message.string(key: XPCMessage.routeKey),
                    stdin: message.fileHandle(key: RuntimeKeys.stdin.rawValue) != nil,
                    closeNow: message.bool(key: RuntimeKeys.closeStdin.rawValue),
                    closeOnEOF: message.bool(key: RuntimeKeys.closeStdinOnEOF.rawValue)
                )
                received.withLock { $0.append(request) }
                xpc_connection_send_message(connection, reply)
            }
            xpc_connection_activate(connection)
        }
        xpc_connection_activate(listener)
        defer { xpc_connection_cancel(listener) }
        let transport = XPCClient(
            connection: xpc_connection_create_from_endpoint(xpc_endpoint_create(listener)),
            label: "test.dedicated.stdin"
        )
        defer { transport.close() }
        let client = ManagedRuntimeClient.dedicated(
            RuntimeClient(id: "fixture", runtime: "fixture", client: transport)
        )
        let stdin = Pipe().fileHandleForReading
        try await client.bootstrap(stdio: [stdin], networkBootstrapInfos: [])
        try await client.bootstrap(stdio: [stdin], networkBootstrapInfos: [], closeStdinOnEOF: true)
        try await client.attach(stdio: [stdin], closeStdinOnEOF: true)
        try await client.attach(stdio: [], closeStdin: true)
        try await client.attach(stdio: [stdin])

        let bootstrap = RuntimeRoutes.bootstrap.rawValue
        let attach = RuntimeRoutes.attach.rawValue
        let observed = received.withLock { $0 }
        let expected = [
            Request(route: bootstrap, stdin: true, closeNow: false, closeOnEOF: false),
            Request(route: bootstrap, stdin: true, closeNow: false, closeOnEOF: true),
            Request(route: attach, stdin: true, closeNow: false, closeOnEOF: true),
            Request(route: attach, stdin: false, closeNow: true, closeOnEOF: false),
            Request(route: attach, stdin: true, closeNow: false, closeOnEOF: false),
        ]
        #expect(observed == expected)
    }
}
