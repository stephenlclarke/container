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

import Darwin
import Foundation

/// The CLI reads this only after the API server has enrolled and answered its health check.
/// Absence denotes the original, unversioned provider and gateway directories.
package enum EngineProviderGeneration {
    private static let filename = "active-generation"

    package static func active(in root: URL) throws -> UUID? {
        let url = root.appendingPathComponent(filename)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
            info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0, info.st_size == 36
        else { throw POSIXError(.EINVAL) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try file.read(upToCount: 37), data.count == 36,
            let uuid = UUID(uuidString: String(decoding: data, as: UTF8.self))
        else { throw POSIXError(.EINVAL) }
        return uuid
    }

    package static func activate(_ id: UUID, in root: URL) throws {
        let temporary = root.appendingPathComponent(".generation-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer {
            close(fd)
            unlink(temporary.path)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try file.write(contentsOf: Data(id.uuidString.lowercased().utf8))
        try file.synchronize()
        guard rename(temporary.path, root.appendingPathComponent(filename).path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
