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

import ArgumentParser
import ContainerAPIClient
import ContainerClusterServiceClient
import ContainerLog
import ContainerPersistence
import ContainerResource
import ContainerizationError
import Darwin
import Foundation
import Logging
import TerminalProgress

public struct ClusterCreate: AsyncParsableCommand {
    public init() {}

    public static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Create and start a local Kubernetes cluster and optional worker nodes",
        discussion: """
            --cpus and --memory size the control-plane node, or the single node if no workers are specified \
            (default 1/4 of host CPUs and memory, minimum 2 CPUs and 2g). \
            Size workers with --workers count=<n>,cpus=<n>,memory=<size>; a group's count defaults to 1, and cpus and memory left out default to the single-node sizes: 1/4 of host CPUs and memory (minimum 2 CPUs and 2g).
            """
    )

    @Option(name: .long, help: "Cluster name")
    var name: String = ClusterHelper.defaultName

    @Flag(name: [.customLong("rm"), .long], help: "Remove the cluster container after it stops")
    var remove: Bool = false

    @OptionGroup(title: "Resource options")
    var resourceFlags: Flags.Resource

    @OptionGroup(title: "Registry options")
    var registryFlags: Flags.Registry

    @OptionGroup(title: "Image fetch options")
    var imageFetchFlags: Flags.ImageFetch

    @Option(help: "Node image reference")
    var nodeImage: String = ClusterHelper.nodeImage

    @Option(name: .long, help: "Optional path to a CNI manifest to apply, or \"NONE\" to skip installing a CNI.")
    var cni: String?

    @Option(
        name: .long,
        help: "Worker nodes to create: a number, or count=<n>,cpus=<n>,memory=<size> (repeat for groups of differently sized workers)",
        transform: { try WorkerGroup(parsing: $0) })
    var workers: [WorkerGroup] = []

    @Flag(help: "Let nodes pull images from the local image store")
    var sharedImageStore = false

    public func validate() throws {
        // Fail before anything is created, the same as invalid --workers values do.
        do {
            if let cpus = resourceFlags.cpus { _ = try Parser.fractionalCPUs(cpus) }
            if let memory = resourceFlags.memory { _ = try Parser.memoryInBytes(memory) }
        } catch {
            throw ValidationError(wrapping: error)
        }

        var total: UInt = 0
        for group in workers {
            // Compare against the remaining room so the running total can't overflow.
            guard group.count <= ClusterConfiguration.maxWorkers - total else {
                throw ValidationError("--workers must total at most \(ClusterConfiguration.maxWorkers) worker nodes")
            }
            total += group.count
        }
    }

    func plan(containerSystemConfig: ContainerSystemConfig, cniManifest: String?) throws -> (ClusterConfiguration, ClusterBootstrapper) {
        let fqdn = ClusterHelper.fqdn(for: name, domain: containerSystemConfig.dns.domain)

        // validate() has already bounded the total by ClusterConfiguration.maxWorkers.
        let workerCount = workers.reduce(0) { $0 + Int($1.count) }

        // Validates the name, node image and worker count; fails before provisioning the node VM.
        let configuration = try ClusterConfiguration.make(
            name: name,
            nodeImage: nodeImage,
            remove: remove,
            sharedImageStore: sharedImageStore,
            workers: UInt(workerCount),
            cni: cni,
            fqdn: fqdn
        )

        let image = LinuxNodeProvisioner.ImageOptions(
            image: nodeImage, scheme: registryFlags.scheme, maxConcurrentDownloads: imageFetchFlags.maxConcurrentDownloads)
        // ClusterConfiguration.make records the control plane first, followed by workers in group order.
        let controlPlane = try LinuxNodeProvisioner(
            node: configuration.nodes[0], cluster: configuration, image: image,
            cpus: resourceFlags.cpus, memory: resourceFlags.memory, containerSystemConfig: containerSystemConfig)
        var workerNodes: [LinuxNodeProvisioner] = []
        for group in workers {
            for _ in 0..<group.count {
                let node = configuration.nodes[workerNodes.count + 1]
                workerNodes.append(
                    try LinuxNodeProvisioner(
                        node: node, cluster: configuration, image: image,
                        cpus: group.cpus.map(Double.init), memory: group.memory, containerSystemConfig: containerSystemConfig))
            }
        }

        let clusterBootstrapper = ClusterBootstrapper(
            configuration: configuration,
            controlPlane: controlPlane,
            workers: workerNodes,
            cniManifest: cniManifest
        )

        return (configuration, clusterBootstrapper)
    }

    public func run() async throws {
        let log = Logger(label: ClusterHelper.pluginName, factory: { _ in StderrLogHandler() })

        let skipCNI = cni?.uppercased() == ClusterHelper.noCNIName
        let cniManifest = try Self.snapshotCNIManifest(at: skipCNI ? nil : cni)

        let containerSystemConfig: ContainerSystemConfig = try await ClientHealthCheck.loadContainerSystemConfig()
        let (configuration, clusterBootstrapper) = try plan(containerSystemConfig: containerSystemConfig, cniManifest: cniManifest)

        let progress = try Self.startProgress(workerCount: clusterBootstrapper.workers.count)
        defer { progress.finish() }

        // Record the cluster before provisioning. Fails `.exists` for a live duplicate and replaces stale records.
        let clusterClient = ClusterClient()
        _ = try await clusterClient.create(configuration: configuration)

        do {
            try await clusterBootstrapper.create(progress: { progress.set(description: $0) }, log: log)
        } catch {
            // `.exists` means a container with this name is already there; the record may belong to another live create.
            if (error as? ContainerizationError)?.code != .exists { try? await clusterClient.delete(name: name) }
            throw error
        }

        progress.finish()
        print(name)
    }

    static func startProgress(workerCount: Int, terminal: FileHandle = .standardError) throws -> ProgressBar {
        let isTTY = isatty(terminal.fileDescriptor) == 1
        // TotalTasks include:
        // start, kubeadm init, one per worker, wait, write kubeconfig.
        let progressConfig = try ProgressConfig(
            terminal: terminal,
            showSpinner: isTTY,
            showTasks: true,
            showItems: true,
            ignoreSmallSize: true,
            totalTasks: 4 + workerCount,
            clearOnFinish: isTTY,
            outputMode: isTTY ? .ansi : .plain
        )

        let progress = ProgressBar(config: progressConfig)
        progress.start()
        return progress
    }

    static func snapshotCNIManifest(
        at path: String?,
        inspect: (Int32, UnsafeMutablePointer<stat>) -> Int32 = { fstat($0, $1) },
        read: (Int32) throws -> Data = {
            try FileHandle(fileDescriptor: $0, closeOnDealloc: false).readToEnd() ?? Data()
        }
    ) throws -> String? {
        guard let path else {
            return nil
        }
        let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let descriptor = Darwin.open(resolvedPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw ContainerizationError(.invalidArgument, message: "failed to open CNI manifest at \(path): \(String(cString: strerror(errno)))")
        }
        defer { Darwin.close(descriptor) }

        do {
            var status = stat()
            guard inspect(descriptor, &status) == 0 else {
                throw ContainerizationError(.invalidArgument, message: "failed to inspect CNI manifest at \(path): \(String(cString: strerror(errno)))")
            }
            guard status.st_mode & S_IFMT == S_IFREG else {
                throw ContainerizationError(.invalidArgument, message: "CNI manifest is not a regular file at \(path)")
            }
            let data = try read(descriptor)
            guard let manifest = String(data: data, encoding: .utf8) else {
                throw ContainerizationError(.invalidArgument, message: "CNI manifest is not valid UTF-8 at \(path)")
            }
            return manifest
        } catch let error as ContainerizationError {
            throw error
        } catch {
            throw ContainerizationError(.invalidArgument, message: "failed to read CNI manifest at \(path): \(error)")
        }
    }
}
