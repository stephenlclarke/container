//===----------------------------------------------------------------------===//
// Copyright © 2027 Apple Inc. and the container project authors.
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
import ContainerRuntimeClient
import ContainerXPC
import ContainerizationError
import Foundation
import Logging
import NIOPosix
import Synchronization
import Testing
import XPC

@testable import ContainerRuntimeLinuxServer

struct RuntimeCleanTests {
    private let log = Logger(label: "test.clean")

    private func service(interval: Duration? = nil) -> RuntimeService {
        let listener = xpc_connection_create(nil, nil)
        xpc_connection_set_event_handler(listener) { _ in }
        xpc_connection_activate(listener)
        return RuntimeService(
            root: FileManager.default.temporaryDirectory, interfaceStrategies: [:],
            eventLoopGroup: MultiThreadedEventLoopGroup.singleton, connection: listener,
            cleanInterval: interval, log: log
        )
    }

    @Test func trimsOnlyWritableBlockDevices() async throws {
        let mounts: [Filesystem] = [
            .block(format: "ext4", source: "/data.img", destination: "/data", options: []),
            .block(format: "ext4", source: "/ro.img", destination: "/ro", options: ["ro"]),
            Filesystem(),
        ]
        let visited = Mutex<[String]>([])
        let paths = try await RuntimeService.trimFilesystems(id: "ctr", readOnly: true, mounts: mounts, log: log) { path in
            visited.withLock { $0.append(path) }
        }
        #expect(paths == ["/data"])
        #expect(visited.withLock { $0 } == paths)
    }

    @Test func reportsAllFailuresAfterTryingEveryMount() async {
        let mounts: [Filesystem] = [.block(format: "ext4", source: "/data.img", destination: "/data", options: [])]
        let visited = Mutex<[String]>([])
        await #expect {
            _ = try await RuntimeService.trimFilesystems(id: "ctr", readOnly: false, mounts: mounts, log: log) { path in
                visited.withLock { $0.append(path) }
                throw CocoaError(.fileWriteNoPermission)
            }
        } throws: { error in
            guard let error = error as? ContainerizationError else { return false }
            return error.code == .internalError && error.message.contains("ctr: / (") && error.message.contains(", /data (")
        }
        #expect(visited.withLock { $0 } == ["/", "/data"])
    }

    @Test func rejectsMissingIdAndStoppedContainers() async {
        let runtime = service()
        await #expect {
            _ = try await runtime.clean(XPCMessage(route: "clean"))
        } throws: { ($0 as? ContainerizationError)?.code == .invalidArgument }
        let request = XPCMessage(route: "clean")
        request.set(key: RuntimeKeys.id.rawValue, value: "ctr")
        await #expect {
            _ = try await runtime.clean(request)
        } throws: { ($0 as? ContainerizationError)?.code == .invalidState }
        await runtime.performPeriodicClean()
        await runtime.setState(.running)
        await runtime.performPeriodicClean()
        // A failed periodic trim must release the busy flag for manual retries.
        for _ in 0..<2 {
            await #expect {
                _ = try await runtime.clean(request)
            } throws: { ($0 as? ContainerizationError)?.message == "no container found" }
        }
    }

    @Test func disablesNonPositiveIntervalsAndCancelsOnlyOneTimer() async throws {
        for interval: Duration? in [nil, .zero, .seconds(-1)] {
            let runtime = service(interval: interval)
            await runtime.startPeriodicClean()
            #expect(await runtime.periodicCleanTask == nil)
        }
        let runtime = service(interval: .milliseconds(5))
        await runtime.startPeriodicClean()
        let task = try #require(await runtime.periodicCleanTask)
        await runtime.startPeriodicClean()
        #expect(await runtime.periodicCleanTask == task)
        try await Task.sleep(for: .milliseconds(20))
        await runtime.stopPeriodicClean()
        await task.value
        #expect(task.isCancelled)
        #expect(await runtime.periodicCleanTask == nil)
    }
}
