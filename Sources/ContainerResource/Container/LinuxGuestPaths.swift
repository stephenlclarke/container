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

import SystemPackage

/// Resolve paths in the guest image without consulting the host filesystem.
package struct LinuxGuestPaths: Sendable {
    package static let standard = LinuxGuestPaths(root: "/")
    package let root: FilePath

    package init(root: FilePath) {
        self.root = root
    }

    package func path(_ relativePath: String) -> String {
        root.appending(relativePath).string
    }

    package var shell: String { path("bin/sh") }
    package var runtimeDirectory: String { path("run") }
}
