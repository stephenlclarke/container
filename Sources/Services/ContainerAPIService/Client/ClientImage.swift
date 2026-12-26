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

import ContainerImagesServiceClient
import ContainerPersistence
import ContainerResource
import ContainerXPC
import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import TerminalProgress

// MARK: ClientImage structure

public struct ClientImage: Sendable {
    private let contentStore: ContentStore
    public let description: ImageDescription

    public var digest: String { description.digest }
    public var descriptor: Descriptor { description.descriptor }
    public var reference: String { description.reference }

    public init(description: ImageDescription) {
        self.init(description: description, contentStore: RemoteContentStoreClient())
    }

    init(description: ImageDescription, contentStore: ContentStore) {
        self.description = description
        self.contentStore = contentStore
    }

    /// Returns the underlying OCI index for the image.
    public func index() async throws -> Index {
        guard let content: Content = try await contentStore.get(digest: description.digest) else {
            throw ContainerizationError(.notFound, message: "content with digest \(description.digest)")
        }
        return try content.decode()
    }

    /// Returns the manifest for the specified platform.
    public func manifest(for platform: Platform) async throws -> Manifest {
        let index = try await self.index()
        let desc = index.manifests.first { desc in
            desc.platform == platform
        }
        guard let desc else {
            throw ContainerizationError(.unsupported, message: "platform \(platform.description)")
        }
        guard let content: Content = try await contentStore.get(digest: desc.digest) else {
            throw ContainerizationError(.notFound, message: "content with digest \(desc.digest)")
        }
        return try content.decode()
    }

    /// Returns the OCI config for the specified platform.
    public func config(for platform: Platform) async throws -> ContainerizationOCI.Image {
        let manifest = try await self.manifest(for: platform)
        let content = try await self.configContent(from: manifest)
        return try content.decode()
    }

    /// Returns the raw OCI config content for the specified manifest.
    func configContent(from manifest: Manifest) async throws -> Content {
        let desc = manifest.config
        guard let content: Content = try await contentStore.get(digest: desc.digest) else {
            throw ContainerizationError(.notFound, message: "content with digest \(desc.digest)")
        }
        return content
    }

    func configDigests() async throws -> [String] {
        let index = try await self.index()
        var digests: [String] = []
        for descriptor in index.manifests {
            guard descriptor.platform != nil,
                descriptor.annotations?["vnd.docker.reference.type"] != "attestation-manifest",
                [MediaTypes.imageManifest, MediaTypes.dockerManifest].contains(descriptor.mediaType)
            else {
                continue
            }
            guard let content: Content = try await contentStore.get(digest: descriptor.digest) else {
                throw ContainerizationError(.internalError, message: "platform manifest content is missing during config digest lookup")
            }
            let manifest: Manifest = try content.decode()
            digests.append(manifest.config.digest)
        }
        return digests
    }

    /// Returns the resolved OCI descriptor for the image.
    package func resolved() async throws -> Descriptor {
        let index = try await self.index()
        let indirect = index.annotations?[AnnotationKeys.containerizationIndexIndirect]
        // If this is not an indirect index, return its own descriptor
        guard let indirect, ["1", "true"].contains(indirect.lowercased()) else {
            return self.descriptor
        }
        // For indirect indices, return the first (and only) manifest
        guard let manifest = index.manifests.first else {
            throw ContainerizationError(
                .internalError,
                message: "failed to resolve indirect index \(self.digest): no manifests found"
            )
        }
        return manifest
    }
}

// MARK: ClientImage constants

extension ClientImage {
    private static var serviceIdentifier: String {
        ContainerServiceNamespace.current.imagesServiceIdentifier
    }

    private static func newXPCClient() -> XPCClient {
        XPCClient(service: Self.serviceIdentifier)
    }

    private static func newRequest(_ route: ImagesServiceXPCRoute) -> XPCMessage {
        XPCMessage(route: route)
    }

}

// MARK: Static methods

extension ClientImage {
    private static let legacyDockerRegistryHost = "docker.io"
    private static let dockerRegistryHost = "registry-1.docker.io"
    private static let defaultDockerRegistryRepo = "library"

    public static func normalizeReference(_ ref: String, containerSystemConfig: ContainerSystemConfig) throws -> String {
        guard ref != containerSystemConfig.vminit.image else {
            // Don't modify the default init image reference.
            // This is to allow for easier local development against
            // an updated containerization.
            return ref
        }
        // Check if the input reference has a domain specified
        var updatedRawReference: String = ref
        let r = try Reference.parse(ref)
        if r.domain == nil {
            updatedRawReference = "\(containerSystemConfig.registry.domain)/\(ref)"
        }

        let updatedReference = try Reference.parse(updatedRawReference)

        // Handle adding the :latest tag if it isn't specified,
        // as well as adding the "library/" repository if it isn't set only if the host is docker.io
        updatedReference.normalize()
        return updatedReference.description
    }

    public static func denormalizeReference(_ ref: String, containerSystemConfig: ContainerSystemConfig) throws -> String {
        var updatedRawReference: String = ref
        let r = try Reference.parse(ref)
        let defaultRegistry = containerSystemConfig.registry.domain
        if r.domain == defaultRegistry {
            updatedRawReference = "\(r.path)"
            if let tag = r.tag {
                updatedRawReference += ":\(tag)"
            } else if let digest = r.digest {
                updatedRawReference += "@\(digest)"
            }
            if defaultRegistry == dockerRegistryHost || defaultRegistry == legacyDockerRegistryHost {
                updatedRawReference.trimPrefix("\(defaultDockerRegistryRepo)/")
            }
        }
        return updatedRawReference
    }

    public static func list(responseTimeout: Duration? = nil) async throws -> [ClientImage] {
        let client = newXPCClient()
        let request = newRequest(.imageList)
        let response = try await client.send(request, responseTimeout: responseTimeout)

        let imageDescriptions = try response.imageDescriptions()
        return imageDescriptions.map { desc in
            ClientImage(description: desc)
        }
    }

    public static func get(names: [String], containerSystemConfig: ContainerSystemConfig) async throws -> (images: [ClientImage], error: [String]) {
        let all = try await self.list()
        return try await Self.lookup(
            names: names,
            in: all,
            containerSystemConfig: containerSystemConfig,
            configDigestResolver: { try await $0.configDigests() }
        )
    }

    static func lookup(
        names: [String],
        in all: [ClientImage],
        containerSystemConfig: ContainerSystemConfig,
        configDigestResolver: ConfigDigestResolver
    ) async throws -> (images: [ClientImage], error: [String]) {
        var errors: [String] = []
        var found: [ClientImage] = []
        for name in names {
            do {
                guard
                    let img = try await Self.match(
                        reference: name,
                        in: all,
                        containerSystemConfig: containerSystemConfig,
                        configDigestResolver: configDigestResolver
                    )
                else {
                    errors.append(name)
                    continue
                }
                found.append(img)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Self.fullConfigDigest(from: name) != nil {
                    throw error
                }
                errors.append(name)
            }
        }
        return (found, errors)
    }

    public static func get(reference: String, containerSystemConfig: ContainerSystemConfig) async throws -> ClientImage {
        guard let found = try await self.getOrNil(reference: reference, containerSystemConfig: containerSystemConfig) else {
            let normalized = (try? self.normalizeReference(reference, containerSystemConfig: containerSystemConfig)) ?? reference
            throw ContainerizationError(
                .notFound,
                message: "image \(reference) (\(normalized)) not found locally; you may wish to pull it with `container image pull \(reference)`"
            )
        }
        return found
    }

    typealias ConfigDigestResolver = @Sendable (ClientImage) async throws -> [String]

    static func match(
        reference: String,
        in all: [ClientImage],
        containerSystemConfig: ContainerSystemConfig,
        configDigestResolver: ConfigDigestResolver
    ) async throws -> ClientImage? {
        if let image = try Self.match(reference: reference, in: all, containerSystemConfig: containerSystemConfig) {
            return image
        }

        guard let requestedDigest = Self.fullConfigDigest(from: reference) else {
            return nil
        }

        // A full SHA-256 digest may already be an image's index digest. Preserve
        // the existing digest-prefix behavior, including its ambiguous case.
        let requestedHash = String(requestedDigest.dropFirst("sha256:".count))
        if all.contains(where: { Self.sha256Identifier(from: $0.digest)?.hasPrefix(requestedHash) == true }) {
            return nil
        }

        var matches: [String: ClientImage] = [:]
        var configDigestsByIndex: [String: [String]] = [:]
        for image in all.sorted(by: { $0.reference < $1.reference }) {
            let configDigests: [String]
            if let cached = configDigestsByIndex[image.digest] {
                configDigests = cached
            } else {
                do {
                    configDigests = try await configDigestResolver(image)
                } catch let error as ContainerizationError where error.isCode(.notFound) {
                    throw ContainerizationError(
                        .internalError,
                        message: "failed to resolve local image content for config digest lookup"
                    )
                }
                configDigestsByIndex[image.digest] = configDigests
            }
            guard configDigests.contains(requestedDigest) else {
                continue
            }
            guard configDigests.count == 1 else {
                throw ContainerizationError(
                    .unsupported,
                    message: "config ID lookup for a multi-platform image requires platform-pinned image selection"
                )
            }
            // Multiple stored names may describe the same image index. Count
            // that image once while keeping distinct indexes ambiguous.
            matches[image.digest] = matches[image.digest] ?? image
            if matches.count > 1 {
                throw ContainerizationError(.invalidArgument, message: "config ID is ambiguous across multiple local images")
            }
        }
        return matches.values.first
    }

    private static func fullConfigDigest(from reference: String) -> String? {
        guard !reference.contains("/") && !reference.contains("@") else {
            return nil
        }
        let components = reference.split(separator: ":", maxSplits: 1)
        guard components.count == 2,
            components[0].lowercased() == "sha256"
        else {
            return nil
        }
        let hash = Array(components[1].utf8)
        guard hash.count == 64,
            hash.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            })
        else {
            return nil
        }
        return "sha256:\(String(decoding: hash, as: UTF8.self).lowercased())"
    }

    static func shouldPullAfterNotFound(reference: String) -> Bool {
        Self.fullConfigDigest(from: reference) == nil
    }

    private static func getOrNil(reference: String, containerSystemConfig: ContainerSystemConfig) async throws -> ClientImage? {
        try await Self.match(
            reference: reference,
            in: try await self.list(),
            containerSystemConfig: containerSystemConfig,
            configDigestResolver: { try await $0.configDigests() }
        )
    }

    /// Returns the total size of an image in bytes.
    /// - Parameter image: The image to get the size for.
    /// - Returns: The full image size in bytes.
    /// - Throws: An error if the image cannot be retrieved.
    public static func getFullImageSize(image: ClientImage) async throws -> Int64 {
        for descriptor in try await image.index().manifests {
            if let referenceType = descriptor.annotations?["vnd.docker.reference.type"],
                referenceType == "attestation-manifest"
            {
                continue
            }

            guard let platform = descriptor.platform else {
                continue
            }

            do {
                let manifest = try await image.manifest(for: platform)
                return
                    descriptor.size + manifest.config.size + manifest.layers.reduce(0) { $0 + $1.size }
            } catch {
                continue
            }
        }
        return 0
    }

    static func match(reference: String, in all: [ClientImage], containerSystemConfig: ContainerSystemConfig) throws -> ClientImage? {
        if let image = all.first(where: { $0.reference == reference }) {
            return image
        }

        if let image = Self.matchDigestPrefix(reference, in: all) {
            return image
        }

        let locallyBuiltImage = try {
            // Check if we have an image whose index descriptor contains the image name
            // as an annotation. Prefer this in all cases, since these are locally built images.
            let r = try Reference.parse(reference)
            r.normalize()
            let withDefaultTag = r.description

            let localImageMatches = all.filter { $0.description.nameFromAnnotation() == withDefaultTag }
            guard localImageMatches.count > 1 else {
                return localImageMatches.first
            }
            // More than one image matched. Check against the tagged reference
            return localImageMatches.first { $0.reference == withDefaultTag }
        }()
        if let locallyBuiltImage {
            return locallyBuiltImage
        }
        // A digest-bearing reference (`name:tag@sha256:...` or `name@sha256:...`)
        // identifies an image by its index descriptor digest. Resolve it against a
        // locally stored image with that digest, including one stored under a tag,
        // so an exact local reference is not normalized to Docker Hub and pulled.
        if let matchByDigest = try Self.matchByDigest(reference: reference, in: all) {
            return matchByDigest
        }

        if let normalizedReference = try? Self.normalizeReference(reference, containerSystemConfig: containerSystemConfig),
            let image = all.first(where: { $0.reference == normalizedReference })
        {
            return image
        }

        return try Self.matchDisplayName(reference, in: all, containerSystemConfig: containerSystemConfig)
    }

    private static func matchDigestPrefix(_ reference: String, in all: [ClientImage]) -> ClientImage? {
        guard let digestPrefix = Self.digestPrefix(from: reference) else {
            return nil
        }
        return Self.uniqueMatch(in: all) { image in
            Self.sha256Identifier(from: image.digest)?.hasPrefix(digestPrefix) == true
        }
    }

    private static func digestPrefix(from reference: String) -> String? {
        let prefix: String
        if reference.hasPrefix("sha256:") {
            prefix = String(reference.dropFirst("sha256:".count))
        } else {
            guard !reference.contains(":") && !reference.contains("/") && !reference.contains("@") else {
                return nil
            }
            prefix = reference
        }
        guard prefix.count >= 12, prefix.allSatisfy(\.isHexDigit) else {
            return nil
        }
        return prefix.lowercased()
    }

    private static func sha256Identifier(from digest: String) -> String? {
        let components = digest.split(separator: ":", maxSplits: 1)
        guard components.count == 2, components[0].lowercased() == "sha256" else {
            return nil
        }
        return components[1].lowercased()
    }

    private static func matchDisplayName(_ reference: String, in all: [ClientImage], containerSystemConfig: ContainerSystemConfig) throws -> ClientImage? {
        let requestedReference = try Reference.parse(reference)
        guard requestedReference.tag == nil && requestedReference.digest == nil else {
            return nil
        }

        return Self.uniqueMatch(in: all) { image in
            guard let storedReference = try? Reference.parse(image.reference) else {
                return false
            }
            if storedReference.name == requestedReference.name {
                return true
            }

            guard
                let displayReference = try? Self.denormalizeReference(image.reference, containerSystemConfig: containerSystemConfig),
                let parsedDisplayReference = try? Reference.parse(displayReference)
            else {
                return false
            }
            return parsedDisplayReference.name == requestedReference.name
        }
    }

    private static func uniqueMatch(in images: [ClientImage], where predicate: (ClientImage) throws -> Bool) rethrows -> ClientImage? {
        var match: ClientImage?
        for image in images {
            guard try predicate(image) else {
                continue
            }
            if match != nil {
                return nil
            }
            match = image
        }
        return match
    }

    // Returns the locally stored image whose index descriptor digest matches the
    // digest component of `reference`, or nil when the reference carries no digest
    // or no local image matches.
    static func matchByDigest(reference: String, in all: [ClientImage]) throws -> ClientImage? {
        guard let digest = try Reference.parse(reference).digest else {
            return nil
        }
        return all.first { $0.digest == digest }
    }

    public static func pull(
        reference: String,
        platform: Platform? = nil,
        scheme: RequestScheme = .https,
        containerSystemConfig: ContainerSystemConfig,
        progressUpdate: ProgressUpdateHandler? = nil,
        maxConcurrentDownloads: Int = 3
    ) async throws -> ClientImage {
        guard maxConcurrentDownloads > 0 else {
            throw ContainerizationError(.invalidArgument, message: "maximum number of concurrent downloads must be greater than 0, got \(maxConcurrentDownloads)")
        }

        let client = newXPCClient()
        let request = newRequest(.imagePull)

        let reference = try self.normalizeReference(reference, containerSystemConfig: containerSystemConfig)
        guard let host = try Reference.parse(reference).domain else {
            throw ContainerizationError(.invalidArgument, message: "could not extract host from reference \(reference)")
        }

        request.set(key: .imageReference, value: reference)
        try request.set(platform: platform)

        let insecure = try scheme.schemeFor(host: host, internalDnsDomain: containerSystemConfig.dns.domain) == .http
        request.set(key: .insecureFlag, value: insecure)
        request.set(key: .maxConcurrentDownloads, value: Int64(maxConcurrentDownloads))

        var progressUpdateClient: ProgressUpdateClient?
        if let progressUpdate {
            progressUpdateClient = await ProgressUpdateClient(for: progressUpdate, request: request)
        }

        let response = try await client.send(request)
        let description = try response.imageDescription()
        let image = ClientImage(description: description)

        await progressUpdateClient?.finish()
        return image
    }

    /// Returns the runnable platforms of an image without pulling layers.
    public static func platforms(
        reference: String,
        scheme: RequestScheme = .https,
        containerSystemConfig: ContainerSystemConfig
    ) async throws -> [Platform] {
        if let image = try await self.getOrNil(reference: reference, containerSystemConfig: containerSystemConfig) {
            do {
                return try await image.index().runnablePlatforms
            } catch let error as ContainerizationError where error.isCode(.notFound) {
                // Index blob missing locally; fall through to the XPC path.
            }
        }

        let reference = try self.normalizeReference(reference, containerSystemConfig: containerSystemConfig)
        guard let host = try Reference.parse(reference).domain else {
            throw ContainerizationError(.invalidArgument, message: "could not extract host from reference \(reference)")
        }

        let insecure = try scheme.schemeFor(host: host, internalDnsDomain: containerSystemConfig.dns.domain) == .http

        let request = newRequest(.imagePlatforms)
        request.set(key: .imageReference, value: reference)
        request.set(key: .insecureFlag, value: insecure)

        let response = try await newXPCClient().send(request)
        guard let data = response.dataNoCopy(key: .ociPlatforms) else {
            throw ContainerizationError(.empty, message: "platforms not received")
        }
        return try JSONDecoder().decode([Platform].self, from: data)
    }

    public static func delete(reference: String, garbageCollect: Bool = false) async throws {
        let client = newXPCClient()
        let request = newRequest(.imageDelete)
        request.set(key: .imageReference, value: reference)
        request.set(key: .garbageCollect, value: garbageCollect)
        let _ = try await client.send(request)
    }

    public static func save(references: [String], out: String, platform: Platform? = nil, containerSystemConfig: ContainerSystemConfig) async throws {
        let (clientImages, errors) = try await get(names: references, containerSystemConfig: containerSystemConfig)
        guard errors.isEmpty else {
            // TODO: Improve error handling here
            throw ContainerizationError(.invalidArgument, message: "one or more image references are invalid: \(errors.joined(separator: ", "))")
        }

        let descriptions = clientImages.map { $0.description }
        let client = Self.newXPCClient()
        let request = Self.newRequest(.imageSave)
        try request.set(descriptions: descriptions)
        request.set(key: .filePath, value: out)
        try request.set(platform: platform)
        let _ = try await client.send(request)
    }

    public static func load(from tarFile: String, force: Bool = false) async throws -> ImageLoadResult {
        let client = newXPCClient()
        let request = newRequest(.imageLoad)
        request.set(key: .filePath, value: tarFile)
        request.set(key: .forceLoad, value: force)
        let reply = try await client.send(request)

        let (descriptions, rejectedMembers) = try reply.loadResults()
        let images = descriptions.map { desc in
            ClientImage(description: desc)
        }
        return ImageLoadResult(images: images, rejectedMembers: rejectedMembers)
    }

    public static func cleanUpOrphanedBlobs() async throws -> ([String], UInt64) {
        let client = newXPCClient()
        let request = newRequest(.imageCleanupOrphanedBlobs)
        let response = try await client.send(request)
        let digests = try response.digests()
        let size = response.uint64(key: .imageSize)
        return (digests, size)
    }

    /// Calculate disk usage for images
    /// - Parameter activeReferences: Set of image references currently in use by containers
    /// - Returns: Tuple of (total count, active count, total size, reclaimable size)
    /// - Throws: An error if active references cannot be encoded or the service request fails.
    public static func calculateDiskUsage(activeReferences: Set<String>) async throws -> (totalCount: Int, activeCount: Int, totalSize: UInt64, reclaimableSize: UInt64) {
        let client = newXPCClient()
        let request = newRequest(.imageDiskUsage)

        // Encode active references
        let activeRefsData = try JSONEncoder().encode(activeReferences)
        request.set(key: .activeImageReferences, value: activeRefsData)

        let response = try await client.send(request)
        let total = Int(response.int64(key: .totalCount))
        let active = Int(response.int64(key: .activeCount))
        let size = response.uint64(key: .imageSize)
        let reclaimable = response.uint64(key: .reclaimableSize)

        return (totalCount: total, activeCount: active, totalSize: size, reclaimableSize: reclaimable)
    }

    public static func fetch(
        reference: String,
        platform: Platform? = nil,
        scheme: RequestScheme = .https,
        containerSystemConfig: ContainerSystemConfig,
        progressUpdate: ProgressUpdateHandler? = nil,
        maxConcurrentDownloads: Int = 3
    ) async throws -> ClientImage {
        do {
            let match = try await self.get(reference: reference, containerSystemConfig: containerSystemConfig)
            if let platform {
                // The image exists, but we dont know if we have the right platform pulled
                // Check if we do, if not pull the requested platform
                _ = try await match.config(for: platform)
            }
            return match
        } catch let err as ContainerizationError {
            guard err.isCode(.notFound) else {
                throw err
            }
            guard Self.shouldPullAfterNotFound(reference: reference) else {
                throw err
            }
            return try await Self.pull(
                reference: reference, platform: platform, scheme: scheme, containerSystemConfig: containerSystemConfig, progressUpdate: progressUpdate,
                maxConcurrentDownloads: maxConcurrentDownloads)
        }
    }
}

// MARK: Instance methods

extension ClientImage {
    public func push(platform: Platform? = nil, scheme: RequestScheme, containerSystemConfig: ContainerSystemConfig, progressUpdate: ProgressUpdateHandler?) async throws {
        let client = Self.newXPCClient()
        let request = Self.newRequest(.imagePush)

        guard let host = try Reference.parse(reference).domain else {
            throw ContainerizationError(.invalidArgument, message: "could not extract host from reference \(reference)")
        }
        request.set(key: .imageReference, value: reference)

        let insecure = try scheme.schemeFor(host: host, internalDnsDomain: containerSystemConfig.dns.domain) == .http
        request.set(key: .insecureFlag, value: insecure)

        try request.set(platform: platform)

        var progressUpdateClient: ProgressUpdateClient?
        if let progressUpdate {
            progressUpdateClient = await ProgressUpdateClient(for: progressUpdate, request: request)
        }
        _ = try await client.send(request)
        await progressUpdateClient?.finish()
    }

    @discardableResult
    public func tag(new: String) async throws -> ClientImage {
        let client = Self.newXPCClient()
        let request = Self.newRequest(.imageTag)
        request.set(key: .imageReference, value: self.description.reference)
        request.set(key: .imageNewReference, value: new)
        let reply = try await client.send(request)
        let description = try reply.imageDescription()
        return ClientImage(description: description)
    }

    // MARK: Snapshot Methods

    public func unpack(platform: Platform?, progressUpdate: ProgressUpdateHandler? = nil) async throws {
        let client = Self.newXPCClient()
        let request = Self.newRequest(.imageUnpack)

        try request.set(description: description)
        try request.set(platform: platform)

        var progressUpdateClient: ProgressUpdateClient?
        if let progressUpdate {
            progressUpdateClient = await ProgressUpdateClient(for: progressUpdate, request: request)
        }

        try await client.send(request)

        await progressUpdateClient?.finish()
    }

    public func deleteSnapshot(platform: Platform?) async throws {
        let client = Self.newXPCClient()
        let request = Self.newRequest(.snapshotDelete)

        try request.set(description: description)
        try request.set(platform: platform)

        try await client.send(request)
    }

    public func getSnapshot(platform: Platform) async throws -> Filesystem {
        let client = Self.newXPCClient()
        let request = Self.newRequest(.snapshotGet)

        try request.set(description: description)
        try request.set(platform: platform)

        let response = try await client.send(request)
        let fs = try response.filesystem()
        return fs
    }

    @discardableResult
    public func getCreateSnapshot(platform: Platform, progressUpdate: ProgressUpdateHandler? = nil) async throws -> Filesystem {
        do {
            return try await self.getSnapshot(platform: platform)
        } catch let err as ContainerizationError {
            guard err.code == .notFound else {
                throw err
            }
            try await self.unpack(platform: platform, progressUpdate: progressUpdate)
            return try await self.getSnapshot(platform: platform)
        }
    }
}

extension XPCMessage {
    fileprivate func set(description: ImageDescription) throws {
        let descData = try JSONEncoder().encode(description)
        self.set(key: .imageDescription, value: descData)
    }

    fileprivate func set(descriptions: [ImageDescription]) throws {
        let descData = try JSONEncoder().encode(descriptions)
        self.set(key: .imageDescriptions, value: descData)
    }

    fileprivate func set(platform: Platform?) throws {
        guard let platform else {
            return
        }
        let platformData = try JSONEncoder().encode(platform)
        self.set(key: .ociPlatform, value: platformData)
    }

    fileprivate func imageDescription() throws -> ImageDescription {
        let responseData = self.dataNoCopy(key: .imageDescription)
        guard let responseData else {
            throw ContainerizationError(.empty, message: "imageDescription not received")
        }
        let description = try JSONDecoder().decode(ImageDescription.self, from: responseData)
        return description
    }

    fileprivate func imageDescriptions() throws -> [ImageDescription] {
        let imagesData = self.dataNoCopy(key: .imageDescriptions)
        guard let imagesData else {
            throw ContainerizationError(.empty, message: "imageDescriptions not received")
        }
        let descriptions = try JSONDecoder().decode([ImageDescription].self, from: imagesData)
        return descriptions
    }

    fileprivate func loadResults() throws -> ([ImageDescription], [String]) {
        let imagesData = self.dataNoCopy(key: .imageDescriptions)
        guard let imagesData else {
            throw ContainerizationError(.empty, message: "imageDescriptions not received")
        }
        let descriptions = try JSONDecoder().decode([ImageDescription].self, from: imagesData)
        let rejectedMembersData = self.dataNoCopy(key: .rejectedMembers)
        guard let rejectedMembersData else {
            throw ContainerizationError(.empty, message: "rejectedMembers not received")
        }
        let rejectedMembers = try JSONDecoder().decode([String].self, from: rejectedMembersData)
        return (descriptions, rejectedMembers)
    }

    fileprivate func filesystem() throws -> Filesystem {
        let responseData = self.dataNoCopy(key: .filesystem)
        guard let responseData else {
            throw ContainerizationError(.empty, message: "filesystem not received")
        }
        let fs = try JSONDecoder().decode(Filesystem.self, from: responseData)
        return fs
    }

    fileprivate func digests() throws -> [String] {
        let responseData = self.dataNoCopy(key: .digests)
        guard let responseData else {
            throw ContainerizationError(.empty, message: "digests not received")
        }
        let digests = try JSONDecoder().decode([String].self, from: responseData)
        return digests
    }
}

extension ImageDescription {
    fileprivate func nameFromAnnotation() -> String? {
        guard let annotations = self.descriptor.annotations else {
            return nil
        }
        guard let name = annotations[AnnotationKeys.containerizationImageName] else {
            return nil
        }
        return name
    }
}
