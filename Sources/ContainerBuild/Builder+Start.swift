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

import ContainerAPIClient
import ContainerPersistence
import ContainerResource
import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Darwin
import Foundation
import Logging
import TerminalProgress

extension Builder {
    public static let builderResourceDir = "builder"

    public struct StartOptions: Sendable {
        let cpus: Int64?
        let memory: String?
        let dns: ContainerConfiguration.DNSConfiguration
        let ssh: BuildSSHForwarding?
        package let debug: Bool
        package let id: String
        let containerSystemConfig: ContainerSystemConfig

        public init(
            cpus: Int64?, memory: String?, dns: Flags.DNS, ssh: BuildSSHForwarding? = nil,
            id: String, containerSystemConfig: ContainerSystemConfig, debug: Bool = false
        ) {
            self.cpus = cpus
            self.memory = memory
            self.dns = Utility.dnsConfiguration(from: dns, defaults: containerSystemConfig.container.dns)
            self.ssh = ssh
            self.debug = debug || containerSystemConfig.build.debug
            self.id = id
            self.containerSystemConfig = containerSystemConfig
        }

        func resources() throws -> ContainerConfiguration.Resources {
            try Parser.resources(
                cpus: cpus.map(Double.init), memory: memory,
                defaultCPUs: containerSystemConfig.build.cpus, defaultMemory: containerSystemConfig.build.memory)
        }

        func configuration(
            image: ImageDescription, environment: [String], exportsMount: String, resources: ContainerConfiguration.Resources, network: String
        ) -> ContainerConfiguration {
            let sshSocketMounts = ssh?.socketMounts ?? []
            let useRosetta = containerSystemConfig.build.rosetta
            let shimArguments = Builder.shimArguments(
                debug: debug,
                useRosetta: useRosetta,
                dnsDomain: dns.domain,
                dnsSearchDomains: dns.searchDomains,
                dnsOptions: dns.options
            )

            let processConfig = ProcessConfiguration(
                executable: LinuxGuestPaths.standard.path("usr/local/bin/container-builder-shim"),
                arguments: shimArguments,
                environment: environment,
                workingDirectory: "/",
                terminal: false,
                user: .id(uid: 0, gid: 0)
            )

            var config = ContainerConfiguration(id: id, image: image, process: processConfig)
            config.resources = resources
            config.ssh = ssh?.isEnabled == true && sshSocketMounts.isEmpty
            config.labels = [
                ResourceLabelKeys.plugin: "builder",
                ResourceLabelKeys.role: ResourceRoleValues.builder,
            ]
            if let targetSSHSocketLabelValue = ssh?.builderSocketLabelValue {
                config.labels[BuildSSHForwarding.builderSocketLabel] = targetSSHSocketLabelValue
            }
            config.capAdd = ["ALL"]
            config.mounts = [
                .init(
                    type: .tmpfs,
                    source: "",
                    destination: LinuxGuestPaths.standard.runtimeDirectory,
                    options: []
                ),
                .init(
                    type: .virtiofs,
                    source: exportsMount,
                    destination: LinuxGuestPaths.standard.path("var/lib/container-builder-shim/exports"),
                    options: []
                ),
            ]
            config.mounts.append(
                contentsOf: sshSocketMounts.map { socketMount in
                    .virtiofs(source: socketMount.hostPath, destination: socketMount.guestPath, options: [])
                })
            // Enable Rosetta only if the user didn't ask to disable it
            config.rosetta = useRosetta

            config.networks = [
                AttachmentConfiguration(network: network, options: AttachmentOptions(hostname: id))
            ]
            config.dns = dns
            return config
        }
    }

    /// Whether a builder was started with debug, judging by the shim arguments it was started with.
    static func debugEnabled(inShimArguments arguments: [String]) -> Bool {
        arguments.contains("--debug")
    }

    /// Starts the builder, or reuses a builder that is already running with the same configuration.
    /// Changing debug settings recreates the builder and stops any current build.
    public static func start(
        options: StartOptions,
        log: Logger,
        progressUpdate: @escaping ProgressUpdateHandler
    ) async throws {
        let containerSystemConfig = options.containerSystemConfig
        let builderContainerId = options.id
        let dns = options.dns
        let debug = options.debug
        let enableSSHForwarding = options.ssh?.isEnabled == true
        let sshSocketMounts = options.ssh?.socketMounts ?? []
        guard ManagedContainer.nameValid(builderContainerId) else {
            throw ContainerizationError(.invalidArgument, message: "container ID \(builderContainerId) is not a valid container ID")
        }
        await progressUpdate([
            .setDescription("Fetching BuildKit image"),
            .setItemsName("blobs"),
        ])
        let taskManager = ProgressTaskCoordinator()
        let fetchTask = await taskManager.startTask()

        let builderImage: String = containerSystemConfig.build.image
        let systemHealth = try await ClientHealthCheck.ping(timeout: .seconds(10))
        let startupLock = try BuilderStartupLock.acquire(
            appRoot: systemHealth.appRoot,
            builderContainerId: builderContainerId
        )
        defer { startupLock.unlock() }
        let exportsMount: String = systemHealth.appRoot
            .appendingPathComponent(Builder.builderResourceDir)
            .absolutePath()

        if !FileManager.default.fileExists(atPath: exportsMount) {
            try FileManager.default.createDirectory(
                atPath: exportsMount,
                withIntermediateDirectories: true,
                attributes: nil
            )
        }

        let builderPlatform = ContainerizationOCI.Platform(arch: "arm64", os: "linux", variant: "v8")

        var targetEnvVars: [String] = []
        if let buildkitColors = ProcessInfo.processInfo.environment["BUILDKIT_COLORS"] {
            targetEnvVars.append("BUILDKIT_COLORS=\(buildkitColors)")
        }
        if ProcessInfo.processInfo.environment["NO_COLOR"] != nil {
            targetEnvVars.append("NO_COLOR=true")
        }
        targetEnvVars.sort()
        let targetSSHAuthSocketPath = options.ssh?.environmentSocketGuestPath
        let targetSSHSocketLabelValue = options.ssh?.builderSocketLabelValue

        let resources = try options.resources()

        let client = ContainerClient()
        let builderImageAliases = try Utility.imageReferenceAliases(
            builderImage,
            containerSystemConfig: containerSystemConfig
        )
        let existingContainer = try? await client.get(id: builderContainerId)
        if let existingContainer {
            let existingImage = existingContainer.configuration.image.reference
            let existingResources = existingContainer.configuration.resources
            let existingEnv = existingContainer.configuration.initProcess.environment
            let existingDNS = existingContainer.configuration.dns
            let existingSSHAuthSocketPath = existingContainer.configuration.labels[BuildSSHForwarding.builderSocketLabel]

            let existingManagedEnv = existingEnv.filter { envVar in
                envVar.hasPrefix("BUILDKIT_COLORS=") || envVar.hasPrefix("NO_COLOR=")
            }.sorted()

            let envChanged = existingManagedEnv != targetEnvVars

            // Check if we need to recreate the builder due to different image
            let imageChanged = !builderImageAliases.contains(existingImage)
            let cpuChanged = existingResources.cpus != resources.cpus
            let memChanged = existingResources.memoryInBytes != resources.memoryInBytes
            let sshChanged =
                enableSSHForwarding
                && existingSSHAuthSocketPath != targetSSHSocketLabelValue
            let dnsChanged = Self.dnsConfigurationChanged(existing: existingDNS, desired: dns)
            let debugChanged =
                Self.debugEnabled(inShimArguments: existingContainer.configuration.initProcess.arguments) != debug

            switch existingContainer.status {
            case .running:
                guard imageChanged || cpuChanged || memChanged || envChanged || dnsChanged || sshChanged || debugChanged else {
                    // If image, mem, cpu, env, DNS, SSH and debug are the same, continue using the existing builder
                    return
                }
                // If they changed, stop and delete the existing builder
                try await client.stop(id: existingContainer.id)
                try await client.delete(id: existingContainer.id)
            case .stopped:
                // If the builder is stopped and matches our requirements, start it
                // Otherwise, delete it and create a new one
                guard imageChanged || cpuChanged || memChanged || envChanged || sshChanged || dnsChanged || debugChanged else {
                    try await startBuildKit(
                        client: client,
                        id: existingContainer.id,
                        sshAuthSocketPath: targetSSHAuthSocketPath,
                        inheritSSHAuthSocketFromEnvironment: sshSocketMounts.isEmpty
                    )
                    return
                }
                try await client.delete(id: existingContainer.id)
            case .paused:
                // A paused builder is still the existing workload. Resume it
                // before reuse or replacement so lifecycle operations remain explicit.
                try await client.unpause(id: existingContainer.id)
                guard imageChanged || cpuChanged || memChanged || envChanged || sshChanged || dnsChanged || debugChanged else {
                    return
                }
                try await client.stop(id: existingContainer.id)
                try await client.delete(id: existingContainer.id)
            case .stopping:
                throw ContainerizationError(
                    .invalidState,
                    message: "builder is stopping, please wait until it is fully stopped before proceeding"
                )
            case .unknown:
                break
            }
        }

        if debug {
            log.warning("builder debug is on: its pprof (port 10000) and BuildKit debug (port 10001) endpoints are reachable at the builder's address without authentication")
        }

        let image = try await ClientImage.fetch(
            reference: builderImage,
            platform: builderPlatform,
            containerSystemConfig: containerSystemConfig,
            progressUpdate: ProgressTaskCoordinator.handler(for: fetchTask, from: progressUpdate)
        )
        // Unpack fetched image before use
        await progressUpdate([
            .setDescription("Unpacking BuildKit image"),
            .setItemsName("entries"),
        ])

        let unpackTask = await taskManager.startTask()
        _ = try await image.getCreateSnapshot(
            platform: builderPlatform,
            progressUpdate: ProgressTaskCoordinator.handler(for: unpackTask, from: progressUpdate)
        )

        let imageDesc = ImageDescription(
            reference: image.reference,
            descriptor: image.descriptor
        )

        let imageConfig = try await image.config(for: builderPlatform).config
        var environment = imageConfig?.env ?? []
        environment.append(contentsOf: targetEnvVars)

        let networkClient = NetworkClient()
        guard let defaultNetwork = try await networkClient.builtin else {
            throw ContainerizationError(.invalidState, message: "default network is not present")
        }
        let config = options.configuration(
            image: imageDesc, environment: environment, exportsMount: exportsMount, resources: resources, network: defaultNetwork.id)

        let kernel = try await {
            await progressUpdate([
                .setDescription("Fetching kernel"),
                .setItemsName("binary"),
            ])

            let kernel = try await ClientKernel.getDefaultKernel(for: .current)
            return kernel
        }()

        await progressUpdate([
            .setDescription("Starting BuildKit container")
        ])

        do {
            try await client.create(
                configuration: config,
                options: .default,
                kernel: kernel
            )
        } catch let error as ContainerizationError where error.code == .exists {
            // A concurrent `container build` invocation already created the builder
            // while we were fetching the image/kernel above. `bootstrap` below is
            // idempotent, so just proceed against the container the winner created.
        }

        try await startBuildKit(
            client: client,
            id: builderContainerId,
            taskManager: taskManager,
            sshAuthSocketPath: targetSSHAuthSocketPath,
            inheritSSHAuthSocketFromEnvironment: sshSocketMounts.isEmpty
        )
        log.debug("starting BuildKit and BuildKit-shim")
    }

    /// The arguments for `container-builder-shim`.
    ///
    /// Debug turns on debug logging for the shim and BuildKit, and debug and profiling endpoints
    /// (pprof on port 10000, BuildKit's debug address on port 10001) that are reachable at the
    /// builder's address without authentication.
    static func shimArguments(
        debug: Bool = false,
        useRosetta: Bool,
        dnsDomain: String? = nil,
        dnsSearchDomains: [String] = [],
        dnsOptions: [String] = []
    ) -> [String] {
        var arguments = [
            "--vsock",
            "--dns-nameserver",
            DNSProxyProtocol.guestAddress,
        ]
        if debug {
            arguments.insert("--debug", at: 0)
        }
        if !useRosetta {
            arguments.append("--enable-qemu")
        }

        let searchDomains =
            dnsSearchDomains.isEmpty
            ? dnsDomain.map { [$0] } ?? []
            : dnsSearchDomains
        for searchDomain in searchDomains {
            arguments.append(contentsOf: ["--dns-search-domain", searchDomain])
        }
        for option in dnsOptions {
            arguments.append(contentsOf: ["--dns-option", option])
        }
        return arguments
    }

    static func dnsConfigurationChanged(
        existing: ContainerConfiguration.DNSConfiguration?,
        desired: ContainerConfiguration.DNSConfiguration
    ) -> Bool {
        let existing = existing ?? .init()
        return existing.nameservers != desired.nameservers
            || existing.domain != desired.domain
            || existing.searchDomains != desired.searchDomains
            || existing.options != desired.options
    }
}

// MARK: - BuildKit Start Helper

/// Starts the BuildKit process within the container
/// This function handles bootstrapping the container and starting the BuildKit process
private func startBuildKit(
    client: ContainerClient,
    id: String,
    taskManager: ProgressTaskCoordinator? = nil,
    sshAuthSocketPath: String? = nil,
    inheritSSHAuthSocketFromEnvironment: Bool = true
) async throws {
    do {
        let io = try ProcessIO.create(
            tty: false,
            interactive: false,
            detach: true
        )
        defer { try? io.close() }

        var dynamicEnv: [String: String] = [:]
        let inheritedSSHAuthSocket = inheritSSHAuthSocketFromEnvironment ? ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] : nil
        if let sshAuthSock = sshAuthSocketPath ?? inheritedSSHAuthSocket {
            dynamicEnv["SSH_AUTH_SOCK"] = sshAuthSock
        }

        let process = try await client.bootstrap(id: id, stdio: io.stdio, dynamicEnv: dynamicEnv)
        try await process.start()
        await taskManager?.finish()
        try io.closeAfterStart()
    } catch {
        try? await client.stop(id: id)
        try? await client.delete(id: id)
        if error is ContainerizationError {
            throw error
        }
        throw ContainerizationError(.internalError, message: "failed to start BuildKit: \(error)")
    }
}
