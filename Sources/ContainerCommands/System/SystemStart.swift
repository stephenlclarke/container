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

import ArgumentParser
import ContainerAPIClient
import ContainerEngineService
import ContainerPersistence
import ContainerPlugin
import ContainerXPC
import ContainerizationError
import ContainerizationOS
import Foundation
import MachineAPIClient
import SystemPackage
import TerminalProgress

extension Application {
    public struct SystemStart: AsyncLoggableCommand {
        public static let configuration = CommandConfiguration(
            commandName: "start",
            abstract: "Start `container` services"
        )

        @Option(
            name: .shortAndLong,
            help: "Path to the root directory for application data",
            transform: { FilePath(FileManager.default.currentDirectoryPath).resolve($0, defaultPath: FilePath($0)) }
        )
        var appRoot = ApplicationRoot.defaultPath

        @Option(
            name: .long,
            help: "Path to the root directory for application executables and plugins",
            transform: { FilePath(FileManager.default.currentDirectoryPath).resolve($0, defaultPath: FilePath($0)) }
        )
        var installRoot = InstallRoot.path

        @Option(
            name: .long,
            help: "Path to the root directory for log data, using macOS log facility if not set",
            transform: { FilePath(FileManager.default.currentDirectoryPath).resolve($0, defaultPath: FilePath($0)) }
        )
        var logRoot: FilePath? = nil

        @Option(
            name: .long,
            help: "Load and unpack the initial filesystem from an OCI image archive before any registry pull",
            completion: .file(),
            transform: { FilePathOps.absolutePath(FilePath($0)) }
        )
        var initImageArchive: FilePath? = nil

        @Flag(
            name: .long,
            inversion: .prefixedEnableDisable,
            help: "Specify whether the default kernel should be installed or not (default: prompt user)"
        )
        var kernelInstall: Bool?

        @Option(
            help: "Number of seconds to wait for API service to become responsive",
            transform: {
                guard let timeoutSeconds = Double($0) else {
                    throw ValidationError("Invalid timeout value: \($0)")
                }
                return .seconds(timeoutSeconds)
            }
        )
        var timeout: Duration = XPCClient.xpcRegistrationTimeout

        @OptionGroup
        public var logOptions: Flags.Logging

        public init() {}

        public func run() async throws {
            let serviceNamespace = try ContainerServiceNamespace.resolve()
            try ConfigurationLoader.copyConfigurationToReadOnly(to: appRoot)
            // Pass appRoot before installRoot: ConfigurationLoader uses first-match-wins
            // precedence, so user-provided config in appRoot overrides the defaults
            // shipped under installRoot. Both layers are passed explicitly because
            // users can override --app-root and --install-root from the CLI, and the
            // loader's default search would otherwise ignore those overrides.
            let containerSystemConfig: ContainerSystemConfig = try await ConfigurationLoader.load(
                configurationFiles: [
                    ConfigurationLoader.configurationFile(in: appRoot, of: .appRoot),
                    ConfigurationLoader.configurationFile(in: installRoot, of: .installRoot),
                ]
            )

            // Without the true path to the binary in the plist, `container-apiserver` won't launch properly.
            // Resolve the symlink to get the true binary path before writing the launchd plist.
            // Gatekeeper / amfid validates code signatures relative to the enclosing .app bundle
            // hierarchy; launching via a symlink outside the bundle fails that check.
            // TODO: Can we use the plugin loader to bootstrap the API server?
            let executablePath = try CommandLine.executablePath
                .removingLastComponent()
                .appending(FilePath.Component("container-apiserver"))
                .resolvingSymlinks()

            var args = [executablePath.string]

            args.append("start")
            if logOptions.debug {
                args.append("--debug")
            }

            let apiServerDataPath = appRoot.appending(FilePath.Component("apiserver"))
            let apiServerDataURL = URL(fileURLWithPath: apiServerDataPath.string)
            try FileManager.default.createDirectory(at: apiServerDataURL, withIntermediateDirectories: true)

            var env = PluginLoader.filterEnvironment()
            env[ApplicationRoot.environmentName] = appRoot.string
            env[InstallRoot.environmentName] = installRoot.string
            env[ContainerServiceNamespace.environmentName] = serviceNamespace.value
            if let logRoot {
                env[LogRoot.environmentName] = logRoot.string
            }
            let plist = LaunchPlist(
                label: serviceNamespace.apiServerIdentifier,
                arguments: args,
                environment: env,
                limitLoadToSessionType: [.Aqua, .Background, .System],
                runAtLoad: true,
                machServices: [serviceNamespace.apiServerIdentifier]
            )

            let plistPath = apiServerDataPath.appending(FilePath.Component("apiserver.plist"))
            let plistURL = URL(fileURLWithPath: plistPath.string)
            let data = try plist.encode()
            try data.write(to: plistURL)

            log.info("Launching container-apiserver...")
            // Registration reuses this plist when it is already active and replaces
            // a same-label service from another application root.
            try ServiceManager.register(plistPath: plistURL.path)

            // Now ping our friendly daemon. Fail if we don't get a response.
            let health: SystemHealth
            do {
                log.info("Testing access to container-apiserver...")
                health = try await ClientHealthCheck.ping(timeout: timeout)
            } catch {
                throw ContainerizationError(
                    .internalError,
                    message: "failed to get a response from apiserver: \(error)"
                )
            }
            try Self.validateAppRoot(requested: appRoot, actual: health.appRoot)

            do {
                log.info("Verifying machine API server is running...")
                _ = try await MachineClient().list()
            } catch {
                throw ContainerizationError(
                    .internalError,
                    message: "failed to get a response from machine API server: \(error)"
                )
            }

            try await startContainerEngineGateway(serviceNamespace: serviceNamespace)

            if await !initImageExists(containerSystemConfig: containerSystemConfig) {
                if let initImageArchive {
                    try await installInitialFilesystemArchive(
                        initImageArchive,
                        initImage: containerSystemConfig.vminit.image,
                        containerSystemConfig: containerSystemConfig
                    )
                } else {
                    try await installInitialFilesystem(
                        initImage: containerSystemConfig.vminit.image
                    )
                }
            }

            guard await !kernelExists() else {
                return
            }
            try await installDefaultKernel(
                kernelURL: containerSystemConfig.kernel.url,
                kernelBinaryPath: containerSystemConfig.kernel.binaryPath,
                kernelDigest: containerSystemConfig.kernel.digest
            )
        }

        private func startContainerEngineGateway(
            serviceNamespace: ContainerServiceNamespace
        ) async throws {
            let configuration = ContainerEngineServiceConfiguration(
                appRoot: appRoot,
                serviceNamespace: serviceNamespace
            )
            let executablePath = try CommandLine.executablePath
                .removingLastComponent()
                .appending(FilePath.Component("container-engine"))
                .resolvingSymlinks()
            let plist = LaunchPlist(
                label: configuration.launchdLabel,
                arguments: try configuration.arguments(
                    executablePath: executablePath
                ),
                environment: [ContainerServiceNamespace.environmentName: serviceNamespace.value],
                limitLoadToSessionType: [.Aqua, .Background, .System],
                runAtLoad: true,
                keepAlive: true
            )
            try configuration.writeLaunchPlist(plist)

            log.info(
                "Launching Container Engine gateway...",
                metadata: [
                    "socket": "\(configuration.publicSocketPath.string)"
                ]
            )
            let wasRegistered = try ServiceManager.isRegistered(
                fullServiceLabel: configuration.launchdLabel
            )
            try ServiceManager.register(
                plistPath: configuration.plistPath.string
            )
            do {
                try await ContainerEngineHealthProbe
                    .waitUntilProviderResponsive(
                        socketPath: configuration.publicSocketPath.string,
                        timeout: timeout
                    )
                return
            } catch {
                guard wasRegistered else {
                    do {
                        try configuration.deregister()
                    } catch let cleanupError {
                        throw ContainerizationError(
                            .internalError,
                            message: "failed to get a response from Container Engine gateway: \(error); launchd cleanup also failed: \(cleanupError)"
                        )
                    }
                    throw ContainerizationError(
                        .internalError,
                        message: "failed to get a response from Container Engine gateway: \(error)"
                    )
                }
                log.info(
                    "Restarting stale Container Engine gateway...",
                    metadata: ["error": "\(error)"]
                )
                try configuration.deregister()
                try ServiceManager.register(
                    plistPath: configuration.plistPath.string
                )
            }

            do {
                try await ContainerEngineHealthProbe
                    .waitUntilProviderResponsive(
                        socketPath: configuration.publicSocketPath.string,
                        timeout: timeout
                    )
            } catch {
                do {
                    try configuration.deregister()
                } catch let cleanupError {
                    throw ContainerizationError(
                        .internalError,
                        message: "failed to get a response from restarted Container Engine gateway: \(error); launchd cleanup also failed: \(cleanupError)"
                    )
                }
                throw ContainerizationError(
                    .internalError,
                    message: "failed to get a response from restarted Container Engine gateway: \(error)"
                )
            }
        }

        static func validateAppRoot(requested: FilePath, actual: URL) throws {
            let requestedURL = URL(fileURLWithPath: requested.string)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            let actualURL = actual.standardizedFileURL.resolvingSymlinksInPath()
            guard requestedURL == actualURL else {
                let actualPath = actualURL.path(percentEncoded: false)
                let requestedPath = requestedURL.path(percentEncoded: false)
                throw ContainerizationError(
                    .invalidState,
                    message: "container-apiserver is running with app root \(actualPath), not requested \(requestedPath); stop it before changing --app-root"
                )
            }
        }

        static func initialFilesystemPullCommand(
            initImage: String
        ) throws -> ImagePull {
            try ImagePull(reference: initImage)
        }

        private func installInitialFilesystem(initImage: String) async throws {
            let pullCommand = try Self.initialFilesystemPullCommand(
                initImage: initImage
            )
            log.info("Installing base container filesystem...")
            try await pullCommand.run()
        }

        private func installInitialFilesystemArchive(
            _ archive: FilePath,
            initImage: String,
            containerSystemConfig: ContainerSystemConfig
        ) async throws {
            let archiveURL = URL(fileURLWithPath: archive.string)
            guard FileManager.default.fileExists(atPath: archiveURL.path) else {
                throw ContainerizationError(
                    .notFound,
                    message: "initial filesystem archive does not exist: \(archive.string)"
                )
            }

            log.info(
                "Loading initial filesystem archive...",
                metadata: ["archive": "\(archive)", "image": "\(initImage)"]
            )
            let result = try await ClientImage.load(from: archive.string)
            guard result.rejectedMembers.isEmpty else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "initial filesystem archive contains rejected members"
                )
            }

            let image: ClientImage
            do {
                image = try await ClientImage.get(
                    reference: initImage,
                    containerSystemConfig: containerSystemConfig
                )
            } catch {
                throw ContainerizationError(
                    .notFound,
                    message: "initial filesystem archive does not contain configured image \(initImage)",
                    cause: error
                )
            }
            try await image.unpack(platform: .current)
        }

        private func installDefaultKernel(kernelURL: URL, kernelBinaryPath: String, kernelDigest: String) async throws {
            var shouldInstallKernel = false
            if kernelInstall == nil {
                log.warning("No default kernel configured.")
                print("Install the recommended default kernel from [\(kernelURL)]? [Y/n]: ", terminator: "")
                guard let read = readLine(strippingNewline: true) else {
                    throw ContainerizationError(.internalError, message: "failed to read user input")
                }
                guard read.lowercased() == "y" || read.count == 0 else {
                    log.info("Please use the `container system kernel set --recommended` command to configure the default kernel")
                    return
                }
                shouldInstallKernel = true
            } else {
                shouldInstallKernel = kernelInstall ?? false
            }
            guard shouldInstallKernel else {
                return
            }
            log.info("Installing kernel...")
            try await KernelSet.downloadAndInstallWithProgressBar(
                tarRemoteURL: kernelURL,
                kernelFilePath: kernelBinaryPath,
                expectedDigest: kernelDigest,
                force: true
            )
        }

        private func initImageExists(containerSystemConfig: ContainerSystemConfig) async -> Bool {
            do {
                let img = try await ClientImage.get(
                    reference: containerSystemConfig.vminit.image,
                    containerSystemConfig: containerSystemConfig
                )
                let _ = try await img.getSnapshot(platform: .current)
                return true
            } catch {
                return false
            }
        }

        private func kernelExists() async -> Bool {
            do {
                try await ClientKernel.getDefaultKernel(for: .current)
                return true
            } catch {
                return false
            }
        }
    }
}
