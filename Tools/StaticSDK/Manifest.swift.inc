
// Appended only to the isolated build manifest. Keep the package's local
// targets, features, resources and version definitions in one place.
let sdk = packageRoot.appendingPathComponent("sdk")
let layerNames = ["containerization", "container-engine-api", "swift-dependencies"]
var imports: [String] = []
var archives: [String] = []
for name in layerNames {
    let directory = sdk.appendingPathComponent(name)
    archives.append(directory.appendingPathComponent("lib\(name).a").path)
    imports += ["-I", directory.path]
    let headers = directory.appendingPathComponent("include")
    if FileManager.default.fileExists(atPath: headers.path) {
        for entry in try FileManager.default.contentsOfDirectory(atPath: headers.path).sorted() {
            let path = headers.appendingPathComponent(entry).path
            imports += ["-Xcc", "-fmodule-map-file=\(path)/module.modulemap", "-Xcc", "-I\(path)"]
        }
    }
}
package.dependencies = []
let localNames = Set(package.targets.map(\.name))
for target in package.targets {
    target.dependencies = target.dependencies.filter { dependency in
        switch dependency {
        case .productItem: return false
        case .byNameItem(let name, _): return localNames.contains(name)
        default: return true
        }
    }
    if target.publicHeadersPath == nil {
        target.swiftSettings = (target.swiftSettings ?? []) + [.unsafeFlags(imports)]
    }
    if target.type == .executable || target.type == .test {
        // Archive extraction on demand misses Swift generic metadata (including
        // ManagedAtomic<Bool> in NIOPosix). Retain all members in tests and tools.
        target.linkerSettings = (target.linkerSettings ?? []) + [
            .unsafeFlags(archives.flatMap { ["-Xlinker", "-force_load", "-Xlinker", $0] }), .linkedLibrary("c++"), .linkedLibrary("z"),
            .linkedLibrary("bz2"), .linkedLibrary("lzma"), .linkedLibrary("archive"),
            .linkedLibrary("iconv"), .linkedFramework("Security"),
        ]
    }
}

// Coverage builds require instrumentation. Omit all distributable commands
// except the builder target imported directly by ContainerBuilderPluginTests.
if ProcessInfo.processInfo.environment["CONTAINER_UNIT_COVERAGE"] == "1" {
    package.products = []
    package.targets.removeAll { $0.type == .executable && $0.name != "container-builder" }
}
