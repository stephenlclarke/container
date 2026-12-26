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

import Foundation
import Testing

@testable import ContainerBuild

struct BuildPipelineCompletionTests {
    @Test(arguments: [false, true])
    func acknowledgesOutputRegardlessOfTerminalVisibility(quiet: Bool) async throws {
        let pipe = Pipe()
        let handler = try BuildStdio(quiet: quiet, output: pipe.fileHandleForWriting)
        let (messages, sender) = AsyncStream<ClientStream>.makeStream()
        var packet = ServerStream()
        packet.buildID = "quiet-build"
        packet.io.data = Data("builder output".utf8)

        try await handler.handle(sender, packet)
        sender.finish()
        try pipe.fileHandleForWriting.close()

        var replies = messages.makeAsyncIterator()
        let reply = try #require(await replies.next())
        #expect(reply.buildID == packet.buildID)
        #expect(reply.command.id == packet.buildID)
        #expect(!reply.command.command.isEmpty)
        #expect(await replies.next() == nil)
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        #expect(output == (quiet ? Data() : packet.io.data))
    }

    @Test
    func commandCompleteEndsTheBuildPipeline() {
        var completion = Com_Apple_Container_Build_V1_RunComplete()
        completion.id = "build-id"
        var packet = ServerStream()
        packet.buildID = "build-id"
        packet.commandComplete = completion

        #expect(throws: Builder.Error.self) {
            try BuildPipeline.throwIfBuildComplete(packet)
        }
    }

    @Test
    func nonCompletionPacketsContinueTheBuildPipeline() throws {
        try BuildPipeline.throwIfBuildComplete(ServerStream())
    }
}
