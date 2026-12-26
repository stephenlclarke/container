// swift-tools-version: 6.2
//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the container project authors.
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

// The swift-tools-version declares the minimum version of Swift required to build this package.

import Foundation
import PackageDescription

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

func resolvedPackagePin(identity: String) -> [String: Any]? {
    guard
        let data = try? Data(contentsOf: packageRoot.appending(path: "Package.resolved")),
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let pins = object["pins"] as? [[String: Any]]
    else {
        return nil
    }
    return pins.first { ($0["identity"] as? String) == identity }
}

func resolvedPackageLocation(identity: String) -> String? {
    resolvedPackagePin(identity: identity)?["location"] as? String
}

func resolvedPackageState(identity: String, key: String) -> String? {
    guard let state = resolvedPackagePin(identity: identity)?["state"] as? [String: Any] else {
        return nil
    }
    return state[key] as? String
}

func githubRepositoryPath(from location: String) -> String {
    var repository = location
    for prefix in ["https://github.com/", "git@github.com:"] {
        if repository.hasPrefix(prefix) {
            repository.removeFirst(prefix.count)
            break
        }
    }
    if repository.hasSuffix(".git") {
        repository.removeLast(4)
    }
    return repository
}

let releaseVersion = ProcessInfo.processInfo.environment["RELEASE_VERSION"] ?? "0.0.0"
let gitCommit = ProcessInfo.processInfo.environment["GIT_COMMIT"] ?? "unspecified"
let containerSource = ProcessInfo.processInfo.environment["CONTAINER_SOURCE"] ?? "stephenlclarke/container"
let builderShimRepository = ProcessInfo.processInfo.environment["BUILDER_SHIM_REPOSITORY"] ?? "ghcr.io/stephenlclarke/container-builder-shim/builder"
let builderShimVersion = ProcessInfo.processInfo.environment["BUILDER_SHIM_VERSION"] ?? "current-50349008935-197083d4b299"
let builderShimDigest = ProcessInfo.processInfo.environment["BUILDER_SHIM_DIGEST"] ?? "sha256:725db2afe346879631dd89b26ea7f23347145c9e0afc9dcc843bbaee8b29e341"
let scVersion = "0.54.0"
let containerEngineAPIVersion = Version(0, 3, 5)
let containerizationRevision = "46e2ec3c897293e3b7f345b253fe65ff7aa78693"
let containerEngineAPIRevision = "8acc11ae2e81fa5adf60bfa1312c905e2fae8e08"
let scSource =
    ProcessInfo.processInfo.environment["CONTAINERIZATION_SOURCE"]
    ?? resolvedPackageLocation(identity: "containerization").map(githubRepositoryPath(from:))
    ?? "stephenlclarke/containerization"
let scRef =
    ProcessInfo.processInfo.environment["CONTAINERIZATION_REF"]
    ?? containerizationRevision
// Keep the checked-in remote graph reproducible while allowing a matched,
// identity-preserving local graph without mutating SwiftPM editable state.
let containerizationDependency: Package.Dependency = {
    if let path = ProcessInfo.processInfo.environment[
        "CONTAINERIZATION_PACKAGE_PATH"
    ], !path.isEmpty {
        return .package(name: "containerization", path: path)
    }
    return .package(
        url: "https://github.com/\(scSource).git",
        revision: scRef
    )
}()
let containerEngineAPIDependency: Package.Dependency = {
    if let path = ProcessInfo.processInfo.environment[
        "CONTAINER_ENGINE_API_PACKAGE_PATH"
    ], !path.isEmpty {
        return .package(name: "container-engine-api", path: path)
    }
    return .package(
        url: "https://github.com/stephenlclarke/container-engine-api.git",
        revision: containerEngineAPIRevision
    )
}()
let package = Package(
    name: "container",
    platforms: [.macOS("15")],
    products: [
        .executable(name: "container-engine", targets: ["container-engine"]),
        .library(name: "ContainerCommands", targets: ["ContainerCommands"]),
        .library(name: "ContainerBuild", targets: ["ContainerBuild"]),
        .library(name: "ContainerAPIService", targets: ["ContainerAPIService"]),
        .library(name: "ContainerAPIClient", targets: ["ContainerAPIClient"]),
        .library(name: "ContainerImagesService", targets: ["ContainerImagesService", "ContainerImagesServiceClient"]),
        .library(name: "ContainerClusterService", targets: ["ContainerClusterService", "ContainerClusterServiceClient"]),
        .library(name: "ContainerNetworkClient", targets: ["ContainerNetworkClient"]),
        .library(name: "ContainerNetworkServer", targets: ["ContainerNetworkServer"]),
        .library(name: "ContainerNetworkVmnetServer", targets: ["ContainerNetworkVmnetServer"]),
        .library(name: "ContainerResource", targets: ["ContainerResource"]),
        .library(name: "DockerSemanticHelper", targets: ["DockerSemanticHelper"]),
        .library(name: "ContainerLoggingProviders", targets: ["ContainerLoggingProviders"]),
        .library(name: "ContainerTestSupport", targets: ["ContainerTestSupport"]),
        .library(name: "ContainerLog", targets: ["ContainerLog"]),
        .library(name: "ContainerPersistence", targets: ["ContainerPersistence"]),
        .library(name: "ContainerPlugin", targets: ["ContainerPlugin"]),
        .library(name: "ContainerRuntimeClient", targets: ["ContainerRuntimeClient"]),
        .library(name: "ContainerRuntimeLinuxClient", targets: ["ContainerRuntimeLinuxClient"]),
        .library(name: "ContainerRuntimeLinuxServer", targets: ["ContainerRuntimeLinuxServer"]),
        .library(name: "ContainerVersion", targets: ["ContainerVersion"]),
        .library(name: "ContainerXPC", targets: ["ContainerXPC"]),
        .library(name: "ContainerOS", targets: ["ContainerOS"]),
        .library(name: "SocketForwarder", targets: ["SocketForwarder"]),
        .library(name: "TerminalProgress", targets: ["TerminalProgress"]),
        .library(name: "MachineAPIClient", targets: ["MachineAPIClient"]),
        .library(name: "MachineAPIService", targets: ["MachineAPIService"]),
        .library(name: "ContainerCluster", targets: ["ContainerCluster"]),
    ],
    dependencies: [
        .package(url: "https://github.com/awslabs/aws-sdk-swift.git", exact: "1.7.52"),
        .package(url: "https://github.com/smithy-lang/smithy-swift.git", exact: "0.238.0"),
        containerizationDependency,
        containerEngineAPIDependency,
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.7.0"),
        .package(url: "https://github.com/apple/swift-collections.git", from: "1.2.0"),
        .package(url: "https://github.com/apple/swift-configuration", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.13.2"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        .package(
            url: "https://github.com/apple/swift-nio-ssl.git",
            revision: "322f3c2a4a21df31c84ca416bf65ee5e9059e440"
        ),
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.36.0"),
        .package(url: "https://github.com/apple/swift-system.git", from: "1.6.4"),
        .package(url: "https://github.com/grpc/grpc-swift-2.git", from: "2.3.0"),
        .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", from: "2.9.0"),
        .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", from: "2.2.0"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.20.1"),
        .package(url: "https://github.com/swiftlang/swift-docc-plugin.git", from: "1.1.0"),
        .package(url: "https://github.com/mattt/swift-toml.git", from: "2.0.0"),
        .package(url: "https://github.com/mattt/swift-configuration-toml", from: "2.0.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.2.1"),
    ],
    targets: [
        .executableTarget(
            name: "container",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                "ContainerAPIClient",
                "ContainerCommands",
            ],
            path: "Sources/CLI"
        ),
        .testTarget(
            name: "IntegrationTests",
            dependencies: [
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
                .product(name: "TOML", package: "swift-toml"),
                "ContainerAPIClient",
                "ContainerLog",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerResource",
                "ContainerTestSupport",
                "MachineAPIClient",
                "Yams",
            ],
            path: "Tests/IntegrationTests"
        ),
        .target(
            name: "ContainerCommands",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "TOML", package: "swift-toml"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
                .product(name: "ContainerEngineService", package: "container-engine-api"),
                "ContainerBuild",
                "ContainerAPIClient",
                "ContainerImagesServiceClient",
                "ContainerLog",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerResource",
                "ContainerRuntimeClient",
                "ContainerRuntimeLinuxClient",
                "ContainerVersion",
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerXPC",
                "MachineAPIClient",
                "TerminalProgress",
                "Yams",
            ],
            path: "Sources/ContainerCommands"
        ),
        .target(
            name: "ContainerBuild",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerAPIClient",
                "ContainerImagesServiceClient",
                "ContainerLog",
                "ContainerPersistence",
                "ContainerResource",
                "TerminalProgress",
            ]
        ),
        .testTarget(
            name: "ContainerBuildTests",
            dependencies: [
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                "ContainerPersistence",
                "ContainerBuild",
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
        .testTarget(
            name: "ContainerCommandsTests",
            dependencies: [
                "ContainerBuild",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                "ContainerAPIClient",
                "ContainerCommands",
                "ContainerXPC",
                "ContainerResource",
                .product(name: "ContainerizationArchive", package: "containerization"),
            ]
        ),
        .testTarget(
            name: "ClusterPluginTests",
            dependencies: [
                "ContainerAPIClient",
                "ContainerCluster",
                "ContainerClusterServiceClient",
                "ContainerResource",
                "Yams",
            ]
        ),
        .testTarget(
            name: "ContainerClusterServiceTests",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerClusterService",
                "ContainerClusterServiceClient",
                "ContainerResource",
                "ContainerXPC",
            ]
        ),
        .target(
            name: "ContainerCluster",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerAPIClient",
                "ContainerClusterServiceClient",
                "ContainerLog",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerResource",
                "ContainerVersion",
                "TerminalProgress",
                "Yams",
            ]
        ),
        .executableTarget(
            name: "cluster",
            dependencies: ["ContainerCluster"],
            path: "Sources/Plugins/Cluster",
            exclude: ["config.toml", "Resources"]
        ),
        .executableTarget(
            name: "cluster-hoststore",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ClusterHostStoreService",
                "ContainerCluster",
                "ContainerLog",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerVersion",
            ],
            path: "Sources/Plugins/ClusterHostStore",
            exclude: ["config.toml"]
        ),
        .target(
            name: "ClusterHostStoreService",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Containerization", package: "containerization"),
                "ContainerAPIClient",
                "ContainerImagesServiceClient",
                "ContainerPersistence",
            ],
            path: "Sources/Services/ClusterHostStoreService"
        ),
        .testTarget(
            name: "ClusterHostStoreTests",
            dependencies: [
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "Containerization", package: "containerization"),
                "ClusterHostStoreService",
            ]
        ),
        .executableTarget(
            name: "container-apiserver",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "ContainerEngineLogging", package: "container-engine-api"),
                .product(name: "ContainerEngineProviderSession", package: "container-engine-api"),
                .product(name: "ContainerEngineRuntimeSPI", package: "container-engine-api"),
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerAPIService",
                "ContainerAPIClient",
                "ContainerLog",
                "ContainerNetworkClient",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerLoggingProviders",
                "ContainerAWSLogsSDKAdapter",
                "ContainerResource",
                "ContainerVersion",
                "ContainerXPC",
                "ContainerOS",
                "DNSServer",
            ],
            path: "Sources/APIServer"
        ),
        .executableTarget(
            name: "container-engine",
            dependencies: [
                .product(name: "ContainerEngineService", package: "container-engine-api")
            ],
            path: "Sources/ContainerEngineServiceCommand",
            // The @main entry point is explicit even though its file is named main.swift.
            swiftSettings: [.unsafeFlags(["-parse-as-library"])]
        ),
        .target(
            name: "ContainerAPIService",
            dependencies: [
                "COfflineCopyProcess",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
                .product(name: "ContainerEngineLogging", package: "container-engine-api"),
                .product(name: "ContainerEngineProviderSession", package: "container-engine-api"),
                .product(name: "ContainerEngineRouter", package: "container-engine-api"),
                .product(name: "ContainerEngineRuntimeSPI", package: "container-engine-api"),
                .product(name: "ContainerEngineWire", package: "container-engine-api"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
                "CVersion",
                "ContainerAPIClient",
                "ContainerLoggingProviders",
                "ContainerLoggingStorage",
                "ContainerNetworkClient",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerResource",
                "DockerSemanticHelper",
                "ContainerRuntimeClient",
                "ContainerRuntimeLinuxClient",
                "ContainerVersion",
                "ContainerXPC",
                "DNSServer",
                "TerminalProgress",
            ],
            path: "Sources/Services/ContainerAPIService/Server"
        ),
        .testTarget(
            name: "ContainerAPIServiceTests",
            dependencies: [
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "ContainerEngineGateway", package: "container-engine-api"),
                .product(name: "ContainerEngineLogging", package: "container-engine-api"),
                .product(name: "ContainerEngineProviderSession", package: "container-engine-api"),
                .product(name: "ContainerEngineRuntimeSPI", package: "container-engine-api"),
                .product(name: "ContainerEngineService", package: "container-engine-api"),
                .product(name: "ContainerUnixHTTPServer", package: "container-engine-api"),
                .product(name: "ContainerEngineWire", package: "container-engine-api"),
                "ContainerAPIClient",
                "ContainerAPIService",
                "ContainerLoggingProviders",
                "ContainerLoggingStorage",
                .product(name: "ContainerizationExtras", package: "containerization"),
                "ContainerNetworkClient",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerResource",
                "DockerSemanticHelper",
                "ContainerRuntimeLinuxClient",
                "ContainerRuntimeClient",
                "ContainerTestSupport",
                "ContainerXPC",
            ]
        ),
        .target(
            name: "ContainerAPIClient",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "ContainerEngineRuntimeSPI", package: "container-engine-api"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerImagesServiceClient",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerResource",
                "ContainerXPC",
                "DNSServer",
                "TerminalProgress",
            ],
            path: "Sources/Services/ContainerAPIService/Client"
        ),
        .testTarget(
            name: "ContainerAPIClientTests",
            dependencies: [
                .product(name: "Containerization", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerAPIClient",
                "ContainerPersistence",
                "ContainerResource",
                "ContainerTestSupport",
            ]
        ),
        .executableTarget(
            name: "container-core-clusters",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerAPIClient",
                "ContainerClusterService",
                "ContainerClusterServiceClient",
                "ContainerLog",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerResource",
                "ContainerVersion",
                "ContainerXPC",
            ],
            path: "Sources/Plugins/CoreClusters",
            exclude: ["config.toml"]
        ),
        .executableTarget(
            name: "container-core-images",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerImagesService",
                "ContainerLog",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerVersion",
                "ContainerXPC",
            ],
            path: "Sources/Plugins/CoreImages",
            exclude: ["config.toml"]
        ),
        .target(
            name: "ContainerImagesService",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
                "ContainerAPIClient",
                "ContainerImagesServiceClient",
                "ContainerLog",
                "ContainerPersistence",
                "ContainerResource",
                "ContainerXPC",
                "TerminalProgress",
            ],
            path: "Sources/Services/ContainerImagesService/Server"
        ),
        .testTarget(
            name: "ContainerImagesServiceTests",
            dependencies: [
                .product(name: "ContainerizationArchive", package: "containerization"),
                "ContainerImagesService",
                "ContainerResource",
            ]
        ),
        .target(
            name: "ContainerClusterService",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerClusterServiceClient",
                "ContainerPersistence",
                "ContainerResource",
                "ContainerXPC",
            ],
            path: "Sources/Services/ContainerClusterService/Server"
        ),
        .target(
            name: "ContainerClusterServiceClient",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Containerization", package: "containerization"),
                "ContainerResource",
                "ContainerXPC",
            ],
            path: "Sources/Services/ContainerClusterService/Client"
        ),
        .target(
            name: "ContainerImagesServiceClient",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Containerization", package: "containerization"),
                "ContainerXPC",
                "ContainerLog",
            ],
            path: "Sources/Services/ContainerImagesService/Client"
        ),
        .executableTarget(
            name: "container-network-vmnet",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
                "ContainerLog",
                "ContainerNetworkClient",
                "ContainerNetworkServer",
                "ContainerNetworkVmnetServer",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerResource",
                "ContainerVersion",
                "ContainerXPC",
            ],
            path: "Sources/Plugins/NetworkVmnet",
            exclude: ["config.toml"]
        ),
        .target(
            name: "ContainerNetworkClient",
            dependencies: [
                .product(name: "ContainerizationExtras", package: "containerization"),
                "ContainerResource",
                "ContainerXPC",
            ],
            path: "Sources/Services/Network/Client"
        ),
        .target(
            name: "ContainerNetworkServer",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                "ContainerNetworkClient",
                "ContainerResource",
                "ContainerXPC",
                "DNSServer",
            ],
            path: "Sources/Services/Network/Server"
        ),
        .testTarget(
            name: "ContainerNetworkServerTests",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                "ContainerNetworkClient",
                "ContainerNetworkServer",
                "ContainerResource",
                "ContainerXPC",
                "DNSServer",
            ]
        ),
        .target(
            name: "ContainerNetworkVmnetServer",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                "ContainerNetworkServer",
                "ContainerResource",
                "ContainerXPC",
            ],
            path: "Sources/Services/NetworkVmnet/Server"
        ),
        .testTarget(
            name: "ContainerNetworkVmnetServerTests",
            dependencies: [
                .product(name: "ContainerizationExtras", package: "containerization"),
                "ContainerNetworkVmnetServer",
                "ContainerResource",
            ]
        ),
        .target(
            name: "ContainerRuntimeLinuxClient",
            dependencies: [
                .product(name: "ContainerizationOCI", package: "containerization")
            ],
            path: "Sources/Services/RuntimeLinux/Client"
        ),
        .executableTarget(
            name: "container-runtime-linux",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Containerization", package: "containerization"),
                "ContainerLog",
                "ContainerPlugin",
                "ContainerResource",
                "ContainerRuntimeClient",
                "ContainerRuntimeLinuxClient",
                "ContainerRuntimeLinuxServer",
                "ContainerVersion",
                "ContainerXPC",
            ],
            path: "Sources/Plugins/RuntimeLinux",
            exclude: ["config.toml"]
        ),
        .target(
            name: "ContainerRuntimeLinuxServer",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "ContainerEngineRuntimeSPI", package: "container-engine-api"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                "CDNSResolver",
                "ContainerAPIClient",
                "ContainerNetworkClient",
                "ContainerOS",
                "ContainerPersistence",
                "ContainerLoggingStorage",
                "ContainerResource",
                "ContainerRuntimeClient",
                "ContainerRuntimeLinuxClient",
                "ContainerXPC",
                "DNSServer",
                "SocketForwarder",
            ],
            path: "Sources/Services/RuntimeLinux/Server"
        ),
        .target(
            name: "ContainerLoggingStorage",
            dependencies: [
                "ContainerResource",
                "ContainerRuntimeClient",
            ],
            path: "Sources/ContainerLoggingStorage",
            linkerSettings: [.linkedLibrary("compression")]
        ),
        .testTarget(
            name: "ContainerRuntimeLinuxServerTests",
            dependencies: [
                .product(name: "ContainerEngineRuntimeSPI", package: "container-engine-api"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "NIOPosix", package: "swift-nio"),
                "ContainerLoggingStorage",
                "ContainerResource",
                "ContainerRuntimeClient",
                "ContainerRuntimeLinuxServer",
                "ContainerXPC",
                "DNSServer",
            ]
        ),
        .target(
            name: "ContainerRuntimeClient",
            dependencies: [
                "ContainerAPIClient",
                "ContainerResource",
                "ContainerXPC",
            ],
            path: "Sources/Services/Runtime/RuntimeClient"
        ),
        .target(
            name: "ContainerResource",
            dependencies: [
                .product(name: "Collections", package: "swift-collections"),
                .product(name: "ContainerEngineRuntimeSPI", package: "container-engine-api"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "TOML", package: "swift-toml"),
                "ContainerXPC",
                "CAuditToken",
                "CVersion",
                "Yams",
            ]
        ),
        .testTarget(
            name: "ContainerResourceTests",
            dependencies: [
                .product(name: "ContainerEngineRuntimeSPI", package: "container-engine-api"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                "ContainerAPIService",
                "ContainerResource",
            ]
        ),
        .target(
            name: "CSemanticHelperProcess",
            path: "Sources/CSemanticHelperProcess",
            publicHeadersPath: "include"
        ),
        .target(
            name: "COfflineCopyProcess",
            path: "Sources/COfflineCopyProcess",
            publicHeadersPath: "include"
        ),
        .target(
            name: "DockerSemanticHelper",
            dependencies: ["CSemanticHelperProcess"],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .testTarget(
            name: "DockerSemanticHelperTests",
            dependencies: ["DockerSemanticHelper"]
        ),
        .target(
            name: "ContainerLoggingProviders",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                "ContainerResource",
                "DockerSemanticHelper",
            ]
        ),
        .target(
            name: "ContainerAWSLogsSDKAdapter",
            dependencies: [
                .product(name: "AWSClientRuntime", package: "aws-sdk-swift"),
                .product(name: "AWSCloudWatchLogs", package: "aws-sdk-swift"),
                .product(name: "AWSSDKIdentity", package: "aws-sdk-swift"),
                .product(name: "ClientRuntime", package: "smithy-swift"),
                .product(name: "Smithy", package: "smithy-swift"),
                .product(name: "SmithyHTTPAPI", package: "smithy-swift"),
                .product(name: "SmithyIdentity", package: "smithy-swift"),
                "ContainerLoggingProviders",
                "ContainerVersion",
            ]
        ),
        .testTarget(
            name: "ContainerLoggingProvidersTests",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                "ContainerLoggingProviders",
                "ContainerResource",
            ],
            resources: [.copy("Fixtures")]
        ),
        .target(
            name: "ContainerLog",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
            ]
        ),
        .testTarget(
            name: "CLITests",
            dependencies: [
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerLog",
            ]
        ),
        .target(
            name: "ContainerPersistence",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "Configuration", package: "swift-configuration"),
                .product(name: "ConfigurationTOML", package: "swift-configuration-toml"),
                .product(name: "SystemPackage", package: "swift-system"),
                "CVersion",
                "ContainerVersion",
            ]
        ),
        .testTarget(
            name: "ContainerPersistenceTests",
            dependencies: [
                .product(name: "Configuration", package: "swift-configuration"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerPersistence",
                "ContainerTestSupport",
            ]
        ),
        .target(
            name: "ContainerPlugin",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "ContainerizationOS", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "TOML", package: "swift-toml"),
                "ContainerVersion",
                "ContainerXPC",
            ]
        ),
        .testTarget(
            name: "ContainerPluginTests",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                "ContainerPlugin",
            ]
        ),
        .target(
            name: "ContainerXPC",
            dependencies: [
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "Logging", package: "swift-log"),
                "CAuditToken",
            ]
        ),
        .testTarget(
            name: "ContainerXPCTests",
            dependencies: [
                "ContainerXPC"
            ]
        ),
        .target(
            name: "ContainerOS",
            dependencies: [
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
            ],
            path: "Sources/ContainerOS"
        ),
        .testTarget(
            name: "ContainerOSTests",
            dependencies: [
                "ContainerOS"
            ]
        ),
        .target(
            name: "TerminalProgress",
            dependencies: [
                .product(name: "ContainerizationOS", package: "containerization")
            ]
        ),
        .testTarget(
            name: "TerminalProgressTests",
            dependencies: ["TerminalProgress"]
        ),
        .target(
            name: "DNSServer",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
            ]
        ),
        .testTarget(
            name: "DNSServerTests",
            dependencies: [
                "DNSServer"
            ]
        ),
        .target(
            name: "SocketForwarder",
            dependencies: [
                .product(name: "Collections", package: "swift-collections"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
            ]
        ),
        .testTarget(
            name: "SocketForwarderTests",
            dependencies: ["SocketForwarder"]
        ),
        .target(
            name: "ContainerVersion",
            dependencies: [
                .product(name: "SystemPackage", package: "swift-system"),
                "CVersion",
            ]
        ),
        .testTarget(
            name: "ContainerVersionTests",
            dependencies: [
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerVersion",
            ]
        ),
        .target(
            name: "CVersion",
            dependencies: [],
            publicHeadersPath: "include",
            cSettings: [
                .define("CZ_VERSION", to: "\"\(scVersion)\""),
                .define("GIT_COMMIT", to: "\"\(gitCommit)\""),
                .define("RELEASE_VERSION", to: "\"\(releaseVersion)\""),
                .define("CONTAINER_SOURCE", to: "\"\(containerSource)\""),
                .define("CONTAINERIZATION_SOURCE", to: "\"\(scSource)\""),
                .define("CONTAINERIZATION_REF", to: "\"\(scRef)\""),
                .define("CONTAINER_ENGINE_API_VERSION", to: "\"\(containerEngineAPIVersion)\""),
                .define("BUILDER_SHIM_REPOSITORY", to: "\"\(builderShimRepository)\""),
                .define("BUILDER_SHIM_VERSION", to: "\"\(builderShimVersion)\""),
                .define("BUILDER_SHIM_DIGEST", to: "\"\(builderShimDigest)\""),
            ]
        ),
        .target(
            name: "CAuditToken",
            dependencies: [],
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("bsm")
            ]
        ),
        .target(
            name: "CDNSResolver",
            dependencies: [],
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("resolv")
            ]
        ),
        .target(
            name: "ContainerTestSupport",
            dependencies: [
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "TOML", package: "swift-toml"),
                "ContainerAPIClient",
                "ContainerLog",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerResource",
            ]
        ),
        .testTarget(
            name: "ContainerTestSupportTests",
            dependencies: ["ContainerTestSupport"]
        ),
        .target(
            name: "MachineAPIClient",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "Logging", package: "swift-log"),
                "ContainerAPIClient",
                "ContainerPersistence",
                "ContainerResource",
                "ContainerXPC",
                "TerminalProgress",
            ],
            path: "Sources/Services/MachineAPIService/Client"
        ),
        .target(
            name: "MachineAPIService",
            dependencies: [
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerAPIClient",
                "ContainerResource",
                "ContainerRuntimeClient",
                "ContainerXPC",
                "MachineAPIClient",
            ],
            path: "Sources/Services/MachineAPIService/Server"
        ),
        .executableTarget(
            name: "machine-apiserver",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
                "ContainerAPIClient",
                "ContainerLog",
                "ContainerPersistence",
                "ContainerPlugin",
                "ContainerVersion",
                "ContainerXPC",
                "MachineAPIClient",
                "MachineAPIService",
            ],
            path: "Sources/Plugins/MachineAPIServer",
            exclude: ["config.toml", "Resources"]
        ),
        .testTarget(
            name: "MachineAPIServiceTests",
            dependencies: [
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
                "ContainerPersistence",
                "ContainerResource",
                "MachineAPIClient",
                "MachineAPIService",
            ]
        ),
        .testTarget(name: "ContainerBuilderPluginTests", dependencies: ["container-builder"]),
        .executableTarget(
            name: "container-build",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                "ContainerAPIClient",
                "ContainerCommands",
                "TerminalProgress",
            ],
            path: "Sources/Plugins/ContainerBuild",
            exclude: ["config.toml"]
        ),
        .executableTarget(
            name: "container-builder",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "Logging", package: "swift-log"),
                "ContainerAPIClient",
                "ContainerBuild",
                "ContainerLog",
                "ContainerPersistence",
                "ContainerResource",
                "TerminalProgress",
            ],
            path: "Sources/Plugins/ContainerBuilder",
            exclude: ["config.toml"]
        ),
    ]
)
