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
import Darwin
import Foundation
import Testing

@testable import ContainerCluster

@Suite("ClusterCreate --workers flag")
struct ClusterCreateWorkersFlagTests {
    @Test func defaultsToNoWorkers() throws {
        #expect(try ClusterCreate.parse([]).workers.isEmpty)
    }

    @Test func bareNumber() throws {
        #expect(try ClusterCreate.parse(["--workers", "3"]).workers == [try WorkerGroup(count: 3)])
    }

    @Test func repeatedFlagsAreCollectedInOrder() throws {
        let command = try ClusterCreate.parse(["--workers", "count=2,cpus=2,memory=8g", "--workers", "1"])
        #expect(command.workers == [try WorkerGroup(count: 2, cpus: 2, memory: "8g"), try WorkerGroup(count: 1)])
    }

    @Test func resourceFlagsAreSeparateFromWorkers() throws {
        let command = try ClusterCreate.parse(["--cpus", "1", "--memory", "8g", "--workers", "cpus=2"])
        #expect(command.resourceFlags.cpus == 1)
        #expect(command.resourceFlags.memory == "8g")
        #expect(command.workers == [try WorkerGroup(count: 1, cpus: 2, memory: nil)])
    }

    @Test func totalAtLimitIsAccepted() throws {
        _ = try ClusterCreate.parse(["--workers", "\(ClusterConfiguration.maxWorkers)"])
    }

    @Test func totalOverLimitIsRejected() {
        #expect(throws: (any Error).self) {
            try ClusterCreate.parse(["--workers", "\(ClusterConfiguration.maxWorkers + 1)"])
        }
    }

    @Test func totalOverLimitAcrossGroupsIsRejected() {
        #expect(throws: (any Error).self) {
            try ClusterCreate.parse(["--workers", "600", "--workers", "count=600,cpus=2"])
        }
    }

    @Test func hugeCountsDoNotOverflowTheTotal() {
        #expect(throws: (any Error).self) {
            try ClusterCreate.parse(["--workers", "\(UInt.max)", "--workers", "\(UInt.max)"])
        }
    }

    @Test(arguments: ["abc", "cpus=0", "memory=x", "memory=100m", "count=0,cpus=2", "color=red"])
    func invalidValueIsRejected(_ value: String) {
        #expect(throws: (any Error).self) {
            try ClusterCreate.parse(["--workers", value])
        }
    }

    @Test(arguments: [["--cpus", "99999"], ["--cpus", "0"], ["--memory", "1m"], ["--memory", "x"]])
    func invalidControlPlaneResourcesAreRejectedAtParse(_ args: [String]) {
        #expect(throws: (any Error).self) {
            try ClusterCreate.parse(args + ["--workers", "2"])
        }
    }
}

@Suite("Cluster creation progress")
struct ClusterProgressTests {
    @Test(arguments: [0, 3])
    func redirectedOutputRetainsFinalWorkerCount(workers: Int) throws {
        let pipe = Pipe()
        let progress = try ClusterCreate.startProgress(workerCount: workers, terminal: pipe.fileHandleForWriting)
        progress.set(description: "Starting cluster")
        progress.finish()
        try pipe.fileHandleForWriting.close()
        let output = String(decoding: try pipe.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        #expect(output.contains("[1/\(4 + workers)]"))
        #expect(output.contains("Starting cluster"))
        #expect(output.hasSuffix("\n"))
        #expect(!output.contains("\u{1b}"))
    }

    @Test func terminalRestoresCursorAfterEarlyFinish() throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        let result = openpty(&master, &slave, nil, nil, nil)
        try #require(result == 0)
        defer {
            close(master)
            close(slave)
        }
        let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        let progress = try ClusterCreate.startProgress(workerCount: 1, terminal: terminal)
        progress.finish()
        try #require(fcntl(master, F_SETFL, O_NONBLOCK) != -1)
        var buffer = [UInt8](repeating: 0, count: 4096)
        var bytes: [UInt8] = []
        while true {
            let count = Darwin.read(master, &buffer, buffer.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        let output = String(decoding: bytes, as: UTF8.self)
        #expect(output.hasPrefix("\u{1b}[?25l"))
        #expect(output.hasSuffix("\u{1b}[?25h"))
    }
}
