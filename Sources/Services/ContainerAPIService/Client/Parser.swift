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

import ContainerPersistence
import ContainerResource
import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import DNSServer
import Foundation
import SystemPackage

// MARK: - Collection capacity hints
// Methods in this file build arrays and dictionaries in loops where the final
// size is known from the input parameter count. reserveCapacity() and
// Dictionary(minimumCapacity:) avoid O(log n) reallocation copies as the
// collection grows incrementally. While this is a micro-optimization for each
// individual call, these methods execute on every `container run/create` and
// the savings compound at scale.

/// A parsed volume specification from user input
public struct ParsedVolume {
    public let name: String
    public let destination: String
    public let options: [String]
    public let subpath: String?
    public let isAnonymous: Bool

    public init(
        name: String,
        destination: String,
        options: [String] = [],
        subpath: String? = nil,
        isAnonymous: Bool = false
    ) {
        self.name = name
        self.destination = destination
        self.options = options
        self.subpath = subpath
        self.isAnonymous = isAnonymous
    }
}

/// A parsed read-only filesystem mount sourced from a local OCI image.
public struct ParsedImageMount {
    public let reference: String
    public let destination: String
    public let options: [String]
    public let subpath: String?

    public init(reference: String, destination: String, options: [String] = ["ro"], subpath: String? = nil) {
        self.reference = reference
        self.destination = destination
        self.options = options
        self.subpath = subpath
    }
}

/// Union type for parsed mount specifications
public enum VolumeOrFilesystem {
    case filesystem(Filesystem)
    case volume(ParsedVolume)
    case image(ParsedImageMount)
}

/// A parsed Docker-compatible Linux device mapping.
public struct ParsedDeviceMapping: Equatable, Sendable {
    public let source: String
    public let target: String
    public let permissions: String

    public init(source: String, target: String, permissions: String) {
        self.source = source
        self.target = target
        self.permissions = permissions
    }
}

/// A parsed Docker-compatible GPU device request.
public struct ParsedGPURequest: Equatable, Sendable {
    public let driver: String
    public let count: Int
    public let deviceIDs: [String]
    public let capabilities: [String]
    public let options: [String: String]

    public init(
        driver: String,
        count: Int,
        deviceIDs: [String],
        capabilities: [String],
        options: [String: String]
    ) {
        self.driver = driver
        self.count = count
        self.deviceIDs = deviceIDs
        self.capabilities = capabilities
        self.options = options
    }
}

public struct Parser {
    public static func memoryStringAsMiB(_ memory: String) throws -> Int64 {
        let ram = try Measurement.parse(parsing: memory)
        let mb = ram.converted(to: .mebibytes)
        return Int64(mb.value)
    }

    public static func memoryStringAsBytes(_ memory: String) throws -> UInt64 {
        let ram = try Measurement.parse(parsing: memory)
        let bytes = ram.converted(to: .bytes)
        return UInt64(bytes.value)
    }

    public static func user(
        user: String?, uid: UInt32?, gid: UInt32?,
        defaultUser: ProcessConfiguration.User = .id(uid: 0, gid: 0)
    ) -> (user: ProcessConfiguration.User, groups: [UInt32]) {
        var supplementalGroups: [UInt32] = []
        let user: ProcessConfiguration.User = {
            if let user = user, !user.isEmpty {
                return .raw(userString: user)
            }
            if let uid, let gid {
                return .id(uid: uid, gid: gid)
            }
            if uid == nil, gid == nil {
                // Neither uid nor gid is set. return the default user
                return defaultUser
            }
            // One of uid / gid is left unspecified. Set the user accordingly
            if let uid {
                return .raw(userString: "\(uid)")
            }
            if let gid {
                supplementalGroups.append(gid)
            }
            return defaultUser
        }()
        return (user, supplementalGroups)
    }

    /// Separates supplemental group IDs from names. Names are resolved by the
    /// guest against the container image's group database before process start.
    public static func supplementalGroups(_ groups: [String]) throws -> (ids: [UInt32], names: [String]) {
        var ids: [UInt32] = []
        var names: [String] = []
        ids.reserveCapacity(groups.count)
        names.reserveCapacity(groups.count)

        for group in groups {
            guard !group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ContainerizationError(.invalidArgument, message: "supplemental group cannot be empty")
            }
            if let id = UInt32(group) {
                ids.append(id)
            } else if group.allSatisfy(\.isNumber) {
                throw ContainerizationError(.invalidArgument, message: "invalid supplemental group ID '\(group)'")
            } else {
                names.append(group)
            }
        }
        return (ids.dedupe(), names.dedupe())
    }

    /// Resolve a username/uid/gid triple for an account that's about to be created (as opposed
    /// to `user(user:uid:gid:defaultUser:)`, which selects an *existing* identity to run a
    /// process as). `user` uses the same `<name|uid>[:<gid>]` format, but unlike
    /// `user(user:uid:gid:defaultUser:)` the group component must be numeric — there's no existing
    /// `/etc/group` on the not-yet-created account to resolve a group name against.
    ///
    /// Each of the three pieces is resolved independently, falling back in order from `user`, to
    /// the matching `uid`/`gid` argument, to the default. `user` only wins outright over `uid`/`gid`
    /// when it actually specifies that piece (e.g. `--user 1500 --uid 9999` keeps 1500) — a bare
    /// name in `user` doesn't specify a uid/gid, so `uid`/`gid` still apply in that case.
    public static func userAccount(
        user: String?, uid: UInt32?, gid: UInt32?,
        defaultUsername: String, defaultUID: UInt32, defaultGID: UInt32
    ) throws -> (username: String, uid: UInt32, gid: UInt32) {
        var username = defaultUsername
        var resolvedUID: UInt32?
        var resolvedGID: UInt32?

        if let user, !user.isEmpty {
            let parts = user.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let primary = String(parts[0])

            if !primary.isEmpty {
                if let uidValue = UInt32(primary) {
                    resolvedUID = uidValue
                } else {
                    username = primary
                }
            }

            if parts.count == 2 {
                guard let gidValue = UInt32(parts[1]) else {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "invalid group '\(parts[1])' in --user '\(user)': group must be numeric"
                    )
                }
                resolvedGID = gidValue
            }
        }

        return (username, resolvedUID ?? uid ?? defaultUID, resolvedGID ?? gid ?? defaultGID)
    }

    public static func platform(os: String, arch: String) -> ContainerizationOCI.Platform {
        .init(arch: arch, os: os)
    }

    public static func platform(from platform: String) throws -> ContainerizationOCI.Platform {
        try .init(from: platform)
    }

    /// Validates a requested CPU count against the limits for creating a container.
    ///
    /// - Throws: `.invalidArgument` if `cpus` is less than 1 or more than the host's core count.
    public static func cpus(_ cpus: Int64) throws -> Int {
        try ContainerConfiguration.Resources.validate(cpus: cpus)
        return Int(cpus)
    }

    public static func fractionalCPUs(_ cpus: Double) throws -> Int {
        guard cpus.isFinite, cpus > 0, cpus <= Double(ContainerConfiguration.Resources.maximumCPUs) else {
            throw ContainerizationError(.invalidArgument, message: "cpus must be positive and no more than the host core count")
        }
        return Int(cpus.rounded(.up))
    }

    /// Parses a memory size such as `8g` and validates it against the limits for creating a container.
    ///
    /// - Throws: `.invalidArgument` if `memory` can't be parsed, is out of range, or is below the minimum.
    public static func memoryInBytes(_ memory: String) throws -> UInt64 {
        let value = try Measurement.parse(parsing: memory).converted(to: .bytes).value
        guard value.isFinite, value >= 0, value < Double(UInt64.max) else {
            throw ContainerizationError(.invalidArgument, message: "memory '\(memory)' is out of range")
        }
        let bytes = UInt64(value)
        try ContainerConfiguration.Resources.validate(memoryInBytes: bytes)
        return bytes
    }

    public static func resources(
        cpus: Double?,
        memory: String?,
        cpuPeriod: Int64? = nil,
        cpuQuota: Int64? = nil,
        cpuSet: String? = nil,
        memoryReclaimFloor: String? = nil,
        memoryReclaimHeadroom: String? = nil,
        memoryReclaimHysteresis: String? = nil,
        memoryReclaimInterval: String? = nil,
        memoryReclaimCooldown: String? = nil,
        defaultCPUs: Int,
        defaultMemory: MemorySize,
    ) throws -> ContainerConfiguration.Resources {
        var resource = ContainerConfiguration.Resources()
        resource.cpus = defaultCPUs
        resource.memoryInBytes = defaultMemory.toUInt64(unit: .bytes)

        if let cpus {
            if cpus > 0, let cpuPeriod, cpuPeriod > 0 {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "--cpus and --cpu-period cannot both be set"
                )
            }
            if cpus > 0, let cpuQuota, cpuQuota > 0 {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "--cpus and --cpu-quota cannot both be set"
                )
            }
            guard cpus.isFinite, cpus >= 0 else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "--cpus must be a nonnegative value representable as a CPU quota"
                )
            }
            if cpus == 0 {
                // Docker's zero NanoCPUs value means no CPU quota. Keep the
                // VM allocation unchanged and write cgroup v2's unlimited
                // `max` form through the existing generic CFS primitive.
                resource.cpuQuotaInMicroseconds = -1
            } else {
                let quota = cpus * 100_000
                let vmCPUs = cpus.rounded(.up)
                guard
                    quota >= 1,
                    quota < Double(Int64.max),
                    vmCPUs < Double(Int.max)
                else {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "--cpus must be a positive value representable as a CPU quota"
                    )
                }
                resource.cpus = max(1, Int(vmCPUs))
                resource.cpuQuotaInMicroseconds = Int64(quota.rounded(.down))
            }
        }

        if let cpuPeriod, cpuPeriod != 0 {
            guard cpuPeriod > 0 else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "--cpu-period must be zero or a positive integer"
                )
            }
            resource.cpuPeriodInMicroseconds = UInt64(cpuPeriod)
        }

        if let cpuQuota, cpuQuota != 0 {
            guard cpuQuota >= -1 else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "--cpu-quota must be -1, zero, or a positive integer"
                )
            }
            resource.cpuQuotaInMicroseconds = cpuQuota
        }

        resource.cpuSet = try Parser.cpuSet(cpuSet)

        if let memory {
            resource.memoryInBytes = try Parser.memoryInBytes(memory)
        }

        resource.adaptiveMemoryReclamation = try adaptiveMemoryReclamation(
            floor: memoryReclaimFloor,
            headroom: memoryReclaimHeadroom,
            hysteresis: memoryReclaimHysteresis,
            interval: memoryReclaimInterval,
            cooldown: memoryReclaimCooldown,
            maximumMemoryInBytes: resource.memoryInBytes
        )

        return resource
    }

    private static func adaptiveMemoryReclamation(
        floor: String?,
        headroom: String?,
        hysteresis: String?,
        interval: String?,
        cooldown: String?,
        maximumMemoryInBytes: UInt64
    ) throws -> ContainerConfiguration.Resources.AdaptiveMemoryReclamation? {
        let tuningWasRequested = [headroom, hysteresis, interval, cooldown]
            .contains { $0 != nil }
        guard let floor else {
            guard !tuningWasRequested else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "--memory-reclaim-floor is required when configuring adaptive memory reclamation"
                )
            }
            return nil
        }

        let floorInBytes = try Parser.memoryStringAsBytes(floor)
        let headroomInBytes =
            try headroom.map(Parser.memoryStringAsBytes)
            ?? ContainerConfiguration.Resources.AdaptiveMemoryReclamation.defaultHeadroomInBytes
        let hysteresisInBytes =
            try hysteresis.map(Parser.memoryStringAsBytes)
            ?? ContainerConfiguration.Resources.AdaptiveMemoryReclamation.defaultHysteresisInBytes
        let sampleIntervalInNanoseconds = try adaptiveMemoryDuration(
            interval,
            option: "--memory-reclaim-interval",
            defaultValue: ContainerConfiguration.Resources.AdaptiveMemoryReclamation.defaultSampleIntervalInNanoseconds
        )
        let cooldownInNanoseconds = try adaptiveMemoryDuration(
            cooldown,
            option: "--memory-reclaim-cooldown",
            defaultValue: ContainerConfiguration.Resources.AdaptiveMemoryReclamation.defaultCooldownInNanoseconds
        )

        guard floorInBytes.isMultiple(of: 1.mib()),
            floorInBytes >= 4.mib(),
            floorInBytes <= maximumMemoryInBytes
        else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--memory-reclaim-floor must be a multiple of 1 MiB between 4 MiB and --memory"
            )
        }
        guard headroomInBytes > 0 else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--memory-reclaim-headroom must be positive"
            )
        }
        guard cooldownInNanoseconds >= sampleIntervalInNanoseconds else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--memory-reclaim-cooldown must be at least --memory-reclaim-interval"
            )
        }

        return ContainerConfiguration.Resources.AdaptiveMemoryReclamation(
            floorInBytes: floorInBytes,
            headroomInBytes: headroomInBytes,
            hysteresisInBytes: hysteresisInBytes,
            sampleIntervalInNanoseconds: sampleIntervalInNanoseconds,
            cooldownInNanoseconds: cooldownInNanoseconds
        )
    }

    private static func adaptiveMemoryDuration(
        _ value: String?,
        option: String,
        defaultValue: UInt64
    ) throws -> UInt64 {
        guard let value else {
            return defaultValue
        }
        guard let seconds = ContainerLogTimestampParser.parseDuration(value),
            seconds.isFinite,
            seconds > 0
        else {
            throw ContainerizationError(
                .invalidArgument,
                message: "invalid \(option) duration '\(value)'"
            )
        }
        let nanoseconds = seconds * 1_000_000_000
        guard nanoseconds >= 1,
            nanoseconds < Double(UInt64.max)
        else {
            throw ContainerizationError(
                .invalidArgument,
                message: "invalid \(option) duration '\(value)'"
            )
        }
        return UInt64(nanoseconds.rounded())
    }

    /// Parses an optional Linux CPU-set expression. The cgroup controller is
    /// the authority for its grammar so future valid kernel syntax remains
    /// available through the generic runtime surface.
    public static func cpuSet(_ cpuSet: String?) throws -> String? {
        guard let cpuSet else {
            return nil
        }
        guard !cpuSet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--cpuset-cpus must not be empty"
            )
        }
        return cpuSet
    }

    /// Parses a Docker-compatible pids cgroup limit. Use `-1` for unlimited;
    /// omit the flag to leave the runtime default unchanged.
    public static func pidsLimit(_ limit: Int64?) throws -> Int64? {
        guard let limit else {
            return nil
        }
        guard limit == -1 || limit > 0 else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--pids-limit must be -1 or a positive integer"
            )
        }
        return limit
    }

    /// Parses a Docker-compatible relative CPU scheduling weight. Omit the
    /// flag, or pass zero, to retain the runtime default; explicit weights
    /// start at 2.
    public static func cpuShares(_ shares: UInt64?) throws -> UInt64? {
        guard let shares else {
            return nil
        }
        guard shares != 0 else {
            return nil
        }
        guard shares >= 2 else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--cpu-shares must be at least 2"
            )
        }
        return shares
    }

    /// Parses a relative Linux guest cgroup parent path.
    ///
    /// The runtime reserves the root cgroup path, so callers may select only
    /// descendant components and cannot escape that managed hierarchy.
    public static func cgroupParent(_ parent: String?) throws -> String? {
        guard let parent else {
            return nil
        }

        let components = parent.split(separator: "/", omittingEmptySubsequences: false)
        guard
            !parent.isEmpty,
            !parent.hasPrefix("/"),
            components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--cgroup-parent must be a non-empty relative path without empty, '.' or '..' components"
            )
        }
        return parent
    }

    /// Parses an optional Docker-compatible protected memory reservation.
    /// Omit the flag, or pass zero, to leave the OCI reservation unset.
    public static func memoryReservation(_ reservation: String?) throws -> Int64? {
        guard let reservation else {
            return nil
        }
        let bytes = try Measurement.parse(parsing: reservation).converted(to: .bytes).value
        guard let byteCount = Int64(exactly: bytes), byteCount >= 0 else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--memory-reservation must be between 0 and \(Int64.max) bytes"
            )
        }
        return byteCount == 0 ? nil : byteCount
    }

    /// Parses an optional Docker-compatible combined memory and swap limit.
    /// Omit the flag, or pass zero, to leave the OCI swap limit unset; use
    /// `-1` for the OCI unlimited-swap sentinel.
    public static func memorySwap(_ limit: String?) throws -> Int64? {
        guard let limit else {
            return nil
        }

        if limit.trimmingCharacters(in: .whitespacesAndNewlines) == "-1" {
            return -1
        }

        let bytes = try Measurement.parse(parsing: limit).converted(to: .bytes).value
        guard let byteCount = Int64(exactly: bytes), byteCount == -1 || byteCount >= 0 else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--memory-swap must be -1 or between 0 and \(Int64.max) bytes"
            )
        }
        return byteCount == 0 ? nil : byteCount
    }

    /// Parses repeatable `--sysctl name=value` arguments into the container
    /// configuration model. The runtime decides whether each key is supported
    /// in the container's namespace.
    public static func sysctls(_ specs: [String]) throws -> [String: String] {
        try specs.reduce(into: [:]) { result, spec in
            let parts = spec.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "--sysctl must be formatted as name=value"
                )
            }
            let name = String(parts[0])
            let value = String(parts[1])
            guard !name.isEmpty else {
                throw ContainerizationError(.invalidArgument, message: "--sysctl name must not be empty")
            }
            result[name] = value
        }
    }

    /// Parses repeatable `--blkio` specifications into Linux block I/O
    /// runtime data. The format intentionally mirrors apple/container#1595:
    /// `weight=500` for global settings and
    /// `device=<path-or-major:minor>,read-bps=1048576` for device settings.
    public static func blockIO(specs: [String]) throws -> ContainerizationOCI.LinuxBlockIO? {
        guard !specs.isEmpty else {
            return nil
        }

        var weight: UInt16?
        var leafWeight: UInt16?
        var weightDevices: [ContainerizationOCI.LinuxWeightDevice] = []
        var readBpsDevices: [ContainerizationOCI.LinuxThrottleDevice] = []
        var writeBpsDevices: [ContainerizationOCI.LinuxThrottleDevice] = []
        var readIOPSDevices: [ContainerizationOCI.LinuxThrottleDevice] = []
        var writeIOPSDevices: [ContainerizationOCI.LinuxThrottleDevice] = []

        for spec in specs {
            let pairs = try parseBlockIOSpec(spec)

            if let devicePath = pairs["device"] {
                let device = try parseBlockIODevice(devicePath)

                var deviceWeight: UInt16?
                var deviceLeafWeight: UInt16?
                if let raw = pairs["weight"] {
                    let value = try parseUInt16(raw, name: "weight")
                    try validateBlockIOWeight(value)
                    deviceWeight = value
                }
                if let raw = pairs["leaf-weight"] {
                    let value = try parseUInt16(raw, name: "leaf-weight")
                    try validateBlockIOWeight(value)
                    deviceLeafWeight = value
                }

                if deviceWeight != nil || deviceLeafWeight != nil {
                    weightDevices.append(
                        ContainerizationOCI.LinuxWeightDevice(
                            major: device.major,
                            minor: device.minor,
                            weight: deviceWeight,
                            leafWeight: deviceLeafWeight
                        ))
                }

                if let raw = pairs["read-bps"] {
                    readBpsDevices.append(
                        ContainerizationOCI.LinuxThrottleDevice(
                            major: device.major,
                            minor: device.minor,
                            rate: try parseByteRate(raw)
                        ))
                }
                if let raw = pairs["write-bps"] {
                    writeBpsDevices.append(
                        ContainerizationOCI.LinuxThrottleDevice(
                            major: device.major,
                            minor: device.minor,
                            rate: try parseByteRate(raw)
                        ))
                }
                if let raw = pairs["read-iops"] {
                    readIOPSDevices.append(
                        ContainerizationOCI.LinuxThrottleDevice(
                            major: device.major,
                            minor: device.minor,
                            rate: try parseUInt64(raw, name: "read-iops")
                        ))
                }
                if let raw = pairs["write-iops"] {
                    writeIOPSDevices.append(
                        ContainerizationOCI.LinuxThrottleDevice(
                            major: device.major,
                            minor: device.minor,
                            rate: try parseUInt64(raw, name: "write-iops")
                        ))
                }

                let allowedDeviceKeys: Set<String> = ["device", "weight", "leaf-weight", "read-bps", "write-bps", "read-iops", "write-iops"]
                if let unknown = pairs.keys.first(where: { !allowedDeviceKeys.contains($0) }) {
                    throw ContainerizationError(.invalidArgument, message: "unknown --blkio key '\(unknown)'")
                }
            } else {
                if let raw = pairs["weight"] {
                    let value = try parseUInt16(raw, name: "weight")
                    try validateBlockIOWeight(value)
                    if let existing = weight, existing != value {
                        throw ContainerizationError(.invalidArgument, message: "--blkio weight specified multiple times with conflicting values")
                    }
                    weight = value
                }
                if let raw = pairs["leaf-weight"] {
                    let value = try parseUInt16(raw, name: "leaf-weight")
                    try validateBlockIOWeight(value)
                    if let existing = leafWeight, existing != value {
                        throw ContainerizationError(.invalidArgument, message: "--blkio leaf-weight specified multiple times with conflicting values")
                    }
                    leafWeight = value
                }

                let allowedGlobalKeys: Set<String> = ["weight", "leaf-weight"]
                if let unknown = pairs.keys.first(where: { !allowedGlobalKeys.contains($0) }) {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "--blkio key '\(unknown)' is only valid when 'device=' is also set"
                    )
                }
            }
        }

        return ContainerizationOCI.LinuxBlockIO(
            weight: weight,
            leafWeight: leafWeight,
            weightDevice: weightDevices,
            throttleReadBpsDevice: readBpsDevices,
            throttleWriteBpsDevice: writeBpsDevices,
            throttleReadIOPSDevice: readIOPSDevices,
            throttleWriteIOPSDevice: writeIOPSDevices
        )
    }

    private static func parseBlockIOSpec(_ spec: String) throws -> [String: String] {
        var result: [String: String] = [:]
        for token in spec.split(separator: ",", omittingEmptySubsequences: true) {
            let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "--blkio entries must use 'key=value' (got '\(token)')"
                )
            }
            let key = String(parts[0])
            if result[key] != nil {
                throw ContainerizationError(.invalidArgument, message: "--blkio key '\(key)' specified twice in a single spec")
            }
            result[key] = String(parts[1])
        }
        if result.isEmpty {
            throw ContainerizationError(.invalidArgument, message: "--blkio spec must not be empty")
        }
        return result
    }

    private static func parseBlockIODevice(_ value: String) throws -> (major: Int64, minor: Int64) {
        if value.hasPrefix("/") {
            var info = stat()
            guard stat(value, &info) == 0 else {
                throw ContainerizationError(.notFound, message: "block I/O device path not found: \(value)")
            }
            let rawDevice = UInt32(bitPattern: info.st_rdev)
            return (Int64((rawDevice >> 24) & 0xff), Int64(rawDevice & 0x00ff_ffff))
        }

        let parts = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let major = Int64(parts[0]), let minor = Int64(parts[1]) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--blkio device must be an absolute path or '<major>:<minor>' (got '\(value)')"
            )
        }
        return (major, minor)
    }

    private static func parseByteRate(_ value: String) throws -> UInt64 {
        let measurement = try Measurement.parse(parsing: value)
        let bytes = measurement.converted(to: .bytes).value
        guard bytes.isFinite, bytes >= 0, bytes <= Double(UInt64.max) else {
            throw ContainerizationError(.invalidArgument, message: "--blkio rate '\(value)' is outside the supported range")
        }
        return UInt64(bytes)
    }

    private static func parseUInt16(_ value: String, name: String) throws -> UInt16 {
        guard let parsed = UInt16(value) else {
            throw ContainerizationError(.invalidArgument, message: "--blkio \(name) must be an unsigned 16-bit integer")
        }
        return parsed
    }

    private static func parseUInt64(_ value: String, name: String) throws -> UInt64 {
        guard let parsed = UInt64(value) else {
            throw ContainerizationError(.invalidArgument, message: "--blkio \(name) must be an unsigned 64-bit integer")
        }
        return parsed
    }

    private static func validateBlockIOWeight(_ value: UInt16) throws {
        guard (10...1000).contains(value) else {
            throw ContainerizationError(.invalidArgument, message: "block I/O weight must be between 10 and 1000")
        }
    }

    /// Parses repeatable Docker-compatible `--device-cgroup-rule` values.
    ///
    /// The accepted format is `<type> <major>:<minor> <access>`, for example
    /// `c 1:3 mr` or `a *:* rwm`.
    public static func deviceCgroupRules(_ specs: [String]) throws -> [ContainerizationOCI.LinuxDeviceCgroup] {
        try specs.map(parseDeviceCgroupRule)
    }

    private static func parseDeviceCgroupRule(_ spec: String) throws -> ContainerizationOCI.LinuxDeviceCgroup {
        let fields = spec.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count == 3 else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--device-cgroup-rule must be formatted as '<type> <major>:<minor> <access>'"
            )
        }

        let type = String(fields[0])
        guard ["a", "b", "c"].contains(type) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--device-cgroup-rule type must be one of 'a', 'b', or 'c'"
            )
        }

        let device = fields[1].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard device.count == 2 else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--device-cgroup-rule device must be formatted as '<major>:<minor>'"
            )
        }

        let major = try parseDeviceCgroupRuleNumber(device[0], name: "major")
        let minor = try parseDeviceCgroupRuleNumber(device[1], name: "minor")
        let access = String(fields[2])
        let allowedAccess = Set("rwm")
        guard !access.isEmpty, access.allSatisfy({ allowedAccess.contains($0) }) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--device-cgroup-rule access must contain only 'r', 'w', and 'm'"
            )
        }

        return ContainerizationOCI.LinuxDeviceCgroup(
            allow: true,
            type: type,
            major: major,
            minor: minor,
            access: access
        )
    }

    private static func parseDeviceCgroupRuleNumber(_ value: Substring, name: String) throws -> Int64? {
        if value == "*" {
            return nil
        }
        guard let parsed = Int64(value), parsed >= 0 else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--device-cgroup-rule \(name) must be '*' or a non-negative integer"
            )
        }
        return parsed
    }

    /// Parses repeatable Docker-compatible `--device` values.
    ///
    /// The accepted format is `HOST[:CONTAINER[:PERMISSIONS]]`. `HOST` and
    /// `CONTAINER` must be absolute device paths. When the second field is only
    /// an access string such as `rw`, Docker treats it as permissions and keeps
    /// the container path equal to the host path.
    public static func devices(_ specs: [String]) throws -> [ParsedDeviceMapping] {
        try specs.map(parseDeviceMapping)
    }

    /// Parses repeatable Docker-compatible `--gpus` values.
    public static func gpus(_ specs: [String]) throws -> [ParsedGPURequest] {
        try specs.map(parseGPURequest)
    }

    private static func parseGPURequest(_ spec: String) throws -> ParsedGPURequest {
        let fields = try csvFields(spec, option: "--gpus")
        guard !fields.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "--gpus request cannot be empty")
        }

        var driver = ""
        var count = 0
        var countWasSet = false
        var deviceIDs: [String] = []
        var capabilities: [String] = []
        var options: [String: String] = [:]
        var seen: Set<String> = []

        for field in fields {
            let parts = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0])
            let value = parts.count == 2 ? String(parts[1]) : nil
            let effectiveKey = value == nil ? "count" : key

            guard seen.insert(effectiveKey).inserted else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "--gpus request key '\(effectiveKey)' can be specified only once"
                )
            }

            if value == nil {
                count = try parseGPUCount(key)
                countWasSet = true
                continue
            }

            switch key {
            case "driver":
                driver = value!
            case "count":
                count = try parseGPUCount(value!)
                countWasSet = true
            case "device":
                deviceIDs = value!.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            case "capabilities":
                capabilities = value!.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                capabilities.append("gpu")
            case "options":
                options = try parseGPUOptions(value!)
            default:
                throw ContainerizationError(
                    .invalidArgument,
                    message: "unexpected --gpus request key '\(key)'"
                )
            }
        }

        if !countWasSet && deviceIDs.isEmpty {
            count = 1
        }
        if capabilities.isEmpty {
            capabilities = ["gpu"]
        }

        return ParsedGPURequest(
            driver: driver,
            count: count,
            deviceIDs: deviceIDs,
            capabilities: capabilities,
            options: options
        )
    }

    private static func parseGPUCount(_ value: String) throws -> Int {
        if value == "all" {
            return -1
        }
        guard let count = Int(value) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "invalid GPU count '\(value)': value must be either 'all' or an integer"
            )
        }
        return count
    }

    private static func parseGPUOptions(_ value: String) throws -> [String: String] {
        var options: [String: String] = [:]
        for field in try csvFields(value, option: "--gpus options") {
            let parts = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            options[String(parts[0])] = parts.count == 2 ? String(parts[1]) : ""
        }
        return options
    }

    private static func csvFields(_ value: String, option: String) throws -> [String] {
        var fields: [String] = []
        var field = ""
        var index = value.startIndex
        var quoted = false
        var closedQuote = false

        while index < value.endIndex {
            let character = value[index]
            if quoted {
                if character == "\"" {
                    let next = value.index(after: index)
                    if next < value.endIndex, value[next] == "\"" {
                        field.append("\"")
                        index = value.index(after: next)
                        continue
                    }
                    quoted = false
                    closedQuote = true
                } else {
                    field.append(character)
                }
            } else if character == "," {
                fields.append(field)
                field = ""
                closedQuote = false
            } else if character == "\"" {
                guard field.isEmpty else {
                    throw ContainerizationError(.invalidArgument, message: "\(option) contains an unexpected quote")
                }
                quoted = true
                closedQuote = false
            } else {
                guard !closedQuote else {
                    throw ContainerizationError(.invalidArgument, message: "\(option) contains unexpected text after a quoted field")
                }
                field.append(character)
            }
            index = value.index(after: index)
        }

        guard !quoted else {
            throw ContainerizationError(.invalidArgument, message: "\(option) contains an unterminated quoted field")
        }
        fields.append(field)
        return fields
    }

    private static func parseDeviceMapping(_ spec: String) throws -> ParsedDeviceMapping {
        let parts = spec.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.count <= 3 else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--device must be formatted as HOST[:CONTAINER[:PERMISSIONS]]"
            )
        }

        let source = parts[0]
        guard isAbsoluteDevicePath(source) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--device host path must be absolute (got '\(source)')"
            )
        }

        var target = source
        var permissions = "rwm"

        if parts.count == 2 {
            if isDeviceAccess(parts[1]) {
                permissions = parts[1]
            } else {
                target = parts[1]
            }
        } else if parts.count == 3 {
            target = parts[1]
            permissions = parts[2]
        }

        guard isAbsoluteDevicePath(target) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--device container path must be absolute (got '\(target)')"
            )
        }
        guard isDeviceAccess(permissions) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "--device permissions must contain only 'r', 'w', and 'm'"
            )
        }

        return ParsedDeviceMapping(source: source, target: target, permissions: permissions)
    }

    private static func isAbsoluteDevicePath(_ value: String) -> Bool {
        value.hasPrefix("/") && !value.isEmpty
    }

    private static func isDeviceAccess(_ value: String) -> Bool {
        let allowedAccess = Set("rwm")
        return !value.isEmpty && value.allSatisfy { allowedAccess.contains($0) }
    }

    /// Parses logging flags without resolving driver identity or option
    /// semantics. The Container authority performs that work at create.
    public static func loggingRequest(
        driver: String?,
        options: [String] = []
    ) throws -> ContainerLogRequest {
        var optionMap: [String: String] = [:]
        for (index, option) in options.enumerated() {
            let (key, value) = try Self.logRequestOption(option, index: index)
            optionMap[key] = value
        }
        return ContainerLogRequest(driver: driver, options: optionMap)
    }

    /// Parses the pre-v2 local logging policy for source-compatible callers.
    /// New create paths use ``loggingRequest(driver:options:)`` instead.
    public static func logging(driver: String?, options: [String] = []) throws -> ContainerLogConfiguration {
        let storage: ContainerLogConfiguration.Storage
        switch driver {
        case nil, "":
            storage = .local
        case "json-file", "local":
            storage = .local
        case "none":
            storage = .none
        case let driver?:
            throw ContainerizationError(
                .unsupported,
                message: "unsupported log driver '\(driver)' (supported: json-file, local, none)"
            )
        }

        guard !options.isEmpty else {
            return ContainerLogConfiguration(storage: storage)
        }

        guard storage == .local else {
            let driverName = driver ?? "local"
            throw ContainerizationError(
                .unsupported,
                message: "log options are not supported with log driver '\(driverName)'"
            )
        }

        var maxSizeInBytes: UInt64?
        var maxFileCount: Int?
        for option in options {
            let (key, value) = try Self.logOption(option)
            switch key {
            case "max-size":
                maxSizeInBytes = try Self.logOptionSizeInBytes(value)
            case "max-file":
                maxFileCount = try Self.logOptionFileCount(value)
            default:
                throw ContainerizationError(
                    .unsupported,
                    message: "unsupported log option '\(key)' (supported for local logging: max-size, max-file)"
                )
            }
        }

        return ContainerLogConfiguration(
            storage: storage,
            maxSizeInBytes: maxSizeInBytes,
            maxFileCount: maxFileCount
        )
    }

    private static func logOption(_ option: String) throws -> (key: String, value: String) {
        let parts = option.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw ContainerizationError(.invalidArgument, message: "invalid log option '\(option)' (expected key=value)")
        }

        let key = String(parts[0])
        let value = String(parts[1])
        guard !key.isEmpty, !value.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "invalid log option '\(option)' (expected key=value)")
        }
        return (key, value)
    }

    /// Splits a v2 option without interpreting its driver-specific value. The
    /// authority owns value validation, including whether an empty value is
    /// meaningful. Errors identify only the input position so protected values
    /// cannot be reflected into diagnostics.
    private static func logRequestOption(_ option: String, index: Int) throws -> (key: String, value: String) {
        let parts = option.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else {
            throw ContainerizationError(
                .invalidArgument,
                message: "invalid log option at position \(index + 1) (expected key=value with a non-empty key)"
            )
        }
        return (String(parts[0]), String(parts[1]))
    }

    private static func logOptionSizeInBytes(_ value: String) throws -> UInt64 {
        let bytes: Double
        do {
            bytes = try Measurement<UnitInformationStorage>.parse(parsing: value).converted(to: .bytes).value
        } catch {
            throw ContainerizationError(.invalidArgument, message: "invalid log option max-size '\(value)'", cause: error)
        }

        guard bytes.isFinite, bytes > 0, bytes <= Double(UInt64.max) else {
            throw ContainerizationError(.invalidArgument, message: "invalid log option max-size '\(value)'")
        }

        let result = UInt64(bytes)
        guard result > 0 else {
            throw ContainerizationError(.invalidArgument, message: "invalid log option max-size '\(value)'")
        }
        return result
    }

    private static func logOptionFileCount(_ value: String) throws -> Int {
        guard let count = Int(value), count > 0 else {
            throw ContainerizationError(.invalidArgument, message: "invalid log option max-file '\(value)'")
        }
        return count
    }

    public static func healthCheck(
        command: String?,
        interval: String?,
        retries: Int?,
        startInterval: String?,
        startPeriod: String?,
        timeout: String?,
        disabled: Bool,
        baseProcess: ProcessConfiguration
    ) throws -> ContainerHealthCheck? {
        let hasHealthOptions = [interval, startInterval, startPeriod, timeout].contains { $0 != nil } || retries != nil
        if disabled {
            guard command == nil, !hasHealthOptions else {
                throw ContainerizationError(.invalidArgument, message: "--no-healthcheck cannot be combined with health check options")
            }
            return nil
        }

        guard let command else {
            guard !hasHealthOptions else {
                throw ContainerizationError(.invalidArgument, message: "health check options require --health-cmd")
            }
            return nil
        }

        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "--health-cmd cannot be empty")
        }

        let resolvedRetries: UInt32
        if let retries {
            guard retries >= 0, retries <= Int(UInt32.max) else {
                throw ContainerizationError(.invalidArgument, message: "--health-retries must be between 0 and \(UInt32.max)")
            }
            resolvedRetries = UInt32(retries)
        } else {
            resolvedRetries = ContainerHealthCheck.defaultRetries
        }

        return ContainerHealthCheck(
            process: ProcessConfiguration(
                executable: "/bin/sh",
                arguments: ["-c", command],
                environment: baseProcess.environment,
                workingDirectory: baseProcess.workingDirectory,
                terminal: false,
                user: baseProcess.user,
                supplementalGroups: baseProcess.supplementalGroups,
                supplementalGroupNames: baseProcess.supplementalGroupNames,
                rlimits: baseProcess.rlimits,
                oomScoreAdj: baseProcess.oomScoreAdj
            ),
            intervalInNanoseconds: try healthDuration(interval, option: "--health-interval") ?? ContainerHealthCheck.defaultIntervalInNanoseconds,
            timeoutInNanoseconds: try healthDuration(timeout, option: "--health-timeout") ?? ContainerHealthCheck.defaultTimeoutInNanoseconds,
            startPeriodInNanoseconds: try healthDuration(startPeriod, option: "--health-start-period") ?? ContainerHealthCheck.defaultStartPeriodInNanoseconds,
            startIntervalInNanoseconds: try healthDuration(startInterval, option: "--health-start-interval"),
            retries: resolvedRetries
        )
    }

    private static func healthDuration(_ value: String?, option: String) throws -> UInt64? {
        guard let value else {
            return nil
        }
        guard let seconds = ContainerLogTimestampParser.parseDuration(value), seconds.isFinite, seconds >= 0 else {
            throw ContainerizationError(.invalidArgument, message: "invalid \(option) duration '\(value)'")
        }
        let nanoseconds = seconds * 1_000_000_000
        guard nanoseconds <= Double(UInt64.max) else {
            throw ContainerizationError(.invalidArgument, message: "invalid \(option) duration '\(value)'")
        }
        return UInt64(nanoseconds.rounded())
    }

    public static func createOptions(
        autoRemove: Bool,
        restart: String?,
        restartDelay: String? = nil,
        restartWindow: String? = nil,
        prewarm: Bool = true
    ) throws -> ContainerCreateOptions {
        var restartPolicy = try Self.restartPolicy(restart)
        let restartDelayInNanoseconds = try Self.restartDuration(restartDelay, option: "--restart-delay")
        let restartWindowInNanoseconds = try Self.restartDuration(restartWindow, option: "--restart-window")
        if restartPolicy.mode == .no && (restartDelayInNanoseconds != nil || restartWindowInNanoseconds != nil) {
            throw ContainerizationError(.invalidArgument, message: "restart timing options require --restart")
        }
        restartPolicy = ContainerRestartPolicy(
            mode: restartPolicy.mode,
            maximumRetryCount: restartPolicy.maximumRetryCount,
            retryDelayInNanoseconds: restartDelayInNanoseconds,
            successfulRunDurationInNanoseconds: restartWindowInNanoseconds
        )
        if autoRemove && restartPolicy.mode != .no {
            throw ContainerizationError(
                .invalidArgument,
                message: "--rm cannot be combined with --restart"
            )
        }
        return ContainerCreateOptions(
            autoRemove: autoRemove,
            restartPolicy: restartPolicy,
            prewarm: prewarm
        )
    }

    /// Parses Docker-compatible PID namespace modes supported by this runtime.
    public static func hostPIDNamespace(_ value: String?) throws -> Bool {
        guard let value else {
            return false
        }
        switch value {
        case "host":
            return true
        case "private":
            return false
        default:
            throw ContainerizationError(.invalidArgument, message: "unsupported --pid value '\(value)' (supported: host or private)")
        }
    }

    /// Parses Docker-compatible cgroup namespace modes supported by this runtime.
    public static func hostCgroupNamespace(_ value: String?) throws -> Bool {
        guard let value else {
            return false
        }
        switch value {
        case "host":
            return true
        case "private":
            return false
        default:
            throw ContainerizationError(.invalidArgument, message: "unsupported --cgroupns value '\(value)' (supported: host, private)")
        }
    }

    /// Parses Docker-compatible IPC namespace modes supported by this runtime.
    public static func hostIPCNamespace(_ value: String?) throws -> Bool {
        try hostNamespace(value, flag: "ipc")
    }

    /// Parses Docker-compatible UTS namespace modes supported by this runtime.
    public static func hostUTSNamespace(_ value: String?) throws -> Bool {
        try hostNamespace(value, flag: "uts")
    }

    /// Parses Docker-compatible user namespace modes supported by this runtime.
    /// `host` retains the sandbox VM's existing user namespace; `private`
    /// creates an identity-mapped user namespace inside that guest.
    public static func privateUserNamespace(_ value: String?) throws -> Bool {
        guard let value else {
            return false
        }
        switch value {
        case "host":
            return false
        case "private":
            return true
        default:
            throw ContainerizationError(.invalidArgument, message: "unsupported --userns value '\(value)' (supported: host or private)")
        }
    }

    /// Parses the native virtual-machine isolation contract. Omission is kept
    /// distinct from an explicit dedicated request for durable inspection.
    public static func isolation(_ value: String?) throws -> ContainerIsolationMode? {
        guard let value else {
            return nil
        }
        guard let isolation = ContainerIsolationMode(rawValue: value) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "unsupported --isolation value '\(value)' (supported: dedicated-vm or shared-vm)"
            )
        }
        return isolation
    }

    private static func hostNamespace(_ value: String?, flag: String) throws -> Bool {
        guard let value else {
            return false
        }
        switch value {
        case "host":
            return true
        case "private":
            return false
        default:
            throw ContainerizationError(.invalidArgument, message: "unsupported --\(flag) value '\(value)' (supported: host, private)")
        }
    }

    /// Parses Docker-compatible network host mode from the repeated `--network` option.
    public static func hostNetwork(_ values: [String]) throws -> Bool {
        var requested = false
        for value in values {
            if value == NetworkClient.hostNetworkName {
                requested = true
            } else if value.hasPrefix("\(NetworkClient.hostNetworkName),") {
                throw ContainerizationError(.invalidArgument, message: "--network host does not accept attachment properties")
            }
        }
        return requested
    }

    /// Parses Docker-compatible restart policy values.
    public static func restartPolicy(_ value: String?) throws -> ContainerRestartPolicy {
        guard let value else {
            return .no
        }
        let components = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let modeValue = components.first, !modeValue.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "invalid restart policy '\(value)'")
        }
        guard let mode = ContainerRestartPolicy.Mode(rawValue: String(modeValue)) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "unsupported restart policy '\(value)' (supported: no, on-failure[:max-retries], always, unless-stopped)"
            )
        }

        let retryCount: UInt32?
        if components.count == 2 {
            guard mode == .onFailure else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "restart retry count is only supported with on-failure"
                )
            }
            retryCount = try Self.restartRetryCount(String(components[1]), policy: value)
        } else {
            retryCount = nil
        }

        return ContainerRestartPolicy(mode: mode, maximumRetryCount: retryCount)
    }

    private static func restartRetryCount(_ value: String, policy: String) throws -> UInt32? {
        guard let count = UInt32(value) else {
            throw ContainerizationError(.invalidArgument, message: "invalid restart policy '\(policy)'")
        }
        return count == 0 ? nil : count
    }

    private static func restartDuration(_ value: String?, option: String) throws -> UInt64? {
        guard let value else {
            return nil
        }
        guard let seconds = ContainerLogTimestampParser.parseDuration(value), seconds.isFinite, seconds >= 0 else {
            throw ContainerizationError(.invalidArgument, message: "invalid \(option) duration '\(value)'")
        }
        let nanoseconds = seconds * 1_000_000_000
        guard nanoseconds <= Double(UInt64.max) else {
            throw ContainerizationError(.invalidArgument, message: "invalid \(option) duration '\(value)'")
        }
        return UInt64(nanoseconds.rounded())
    }

    /// Validates a Docker-compatible RFC1123 hostname option.
    public static func hostname(_ value: String?, option: String = "--hostname") throws -> String? {
        guard let value else {
            return nil
        }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "invalid \(option) value: hostname is empty")
        }
        let hostname = normalized.hasSuffix(".") ? String(normalized.dropLast()) : normalized
        guard !hostname.isEmpty, hostname.utf8.count <= 253 else {
            throw ContainerizationError(.invalidArgument, message: "invalid \(option) value '\(value)'")
        }

        let labelPattern = #"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$"#
        let labels = hostname.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            guard label.range(of: labelPattern, options: .regularExpression) != nil else {
                throw ContainerizationError(.invalidArgument, message: "invalid \(option) value '\(value)'")
            }
        }
        return hostname
    }

    /// Parses Docker-compatible `--add-host` host mappings.
    public static func hostEntries(_ rawHosts: [String]) throws -> [ContainerConfiguration.HostEntry] {
        try rawHosts.map { raw in
            let separator = raw.firstIndex(of: "=") ?? raw.firstIndex(of: ":")
            guard let separator else {
                throw ContainerizationError(.invalidArgument, message: "invalid --add-host value '\(raw)' (expected host:ip, host=ip, or host:host-gateway)")
            }

            let hostname = String(raw[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawAddress = String(raw[raw.index(after: separator)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hostname.isEmpty else {
                throw ContainerizationError(.invalidArgument, message: "invalid --add-host value '\(raw)' (hostname is empty)")
            }
            guard !rawAddress.isEmpty else {
                throw ContainerizationError(.invalidArgument, message: "invalid --add-host value '\(raw)' (IP address is empty)")
            }

            let ipAddress: String
            if rawAddress == ContainerConfiguration.HostEntry.hostGatewayAddress {
                ipAddress = ContainerConfiguration.HostEntry.hostGatewayAddress
            } else {
                ipAddress = unbracketedIPAddress(rawAddress)
                do {
                    _ = try IPAddress(ipAddress)
                } catch {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "invalid --add-host value '\(raw)': '\(rawAddress)' is not a valid IPv4 or IPv6 address"
                    )
                }
            }

            return ContainerConfiguration.HostEntry(ipAddress: ipAddress, hostnames: [hostname])
        }
    }

    private static func unbracketedIPAddress(_ value: String) -> String {
        if value.hasPrefix("["), value.hasSuffix("]") {
            return String(value.dropFirst().dropLast())
        }
        return value
    }

    public static func allEnv(imageEnvs: [String], envFiles: [String], envs: [String]) throws -> [String] {
        var combined: [String] = []
        // Image config is untrusted. Bare env var names here must not be expanded from the host
        // process's environment.
        combined.append(contentsOf: imageEnvs.filter { $0.contains("=") })
        for envFile in envFiles {
            let content = try Parser.envFile(path: envFile)
            combined.append(contentsOf: content)
        }
        combined.append(contentsOf: Parser.env(envList: envs))

        let deduped = combined.reduce(into: [String: String](minimumCapacity: combined.count)) { map, entry in
            let key = String(entry.split(separator: "=", maxSplits: 1).first ?? Substring(entry))
            map[key] = entry
        }

        return deduped.map { $0.value }
    }

    public static func envFile(path: String) throws -> [String] {
        // This is a somewhat faithful Go->Swift port of Moby's envfile
        // parsing in the cli:
        // https://github.com/docker/cli/blob/f5a7a3c72eb35fc5ba9c4d65a2a0e2e1bd216bf2/pkg/kvfile/kvfile.go#L81

        let data: Data
        do {
            // Use FileHandle to support named pipes (FIFOs) and process substitutions
            // like --env-file <(echo "KEY=value")
            let fileHandle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? fileHandle.close() }
            data = try fileHandle.readToEnd() ?? Data()
        } catch {
            throw ContainerizationError(
                .invalidArgument,
                message: "failed to read envfile at \(path)",
                cause: error
            )
        }

        guard let content = String(data: data, encoding: .utf8) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "env file \(path) contains invalid utf8 bytes"
            )
        }

        let whiteSpaces = " \t"

        var lines: [String] = []
        let fileLines = content.components(separatedBy: .newlines)

        for line in fileLines {
            let trimmedLine = line.drop(while: { $0.isWhitespace })

            // Skip empty lines and comments
            if trimmedLine.isEmpty || trimmedLine.hasPrefix("#") {
                continue
            }

            let hasValue: Bool
            let variable: String
            let value: String

            if let equalIndex = trimmedLine.firstIndex(of: "=") {
                variable = String(trimmedLine[..<equalIndex])
                value = String(trimmedLine[trimmedLine.index(after: equalIndex)...])
                hasValue = true
            } else {
                variable = String(trimmedLine)
                value = ""
                hasValue = false
            }

            let trimmedVariable = variable.drop(while: { whiteSpaces.contains($0) })
            if trimmedVariable.contains(where: { whiteSpaces.contains($0) }) {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "variable '\(trimmedVariable)' contains whitespaces"
                )
            }

            if trimmedVariable.isEmpty {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "no variable name on line '\(trimmedLine)'"
                )
            }

            if hasValue {
                lines.append("\(trimmedVariable)=\(value)")
            } else {
                // We got just a variable name, try and see if it exists on the host.
                if let envValue = ProcessInfo.processInfo.environment[String(trimmedVariable)] {
                    lines.append("\(trimmedVariable)=\(envValue)")
                }
            }
        }

        return lines
    }

    public static func env(envList: [String]) -> [String] {
        var envVar: [String] = []
        for env in envList {
            var env = env
            // Only inherit from host if no "=" is present (e.g., "--env VAR")
            // "VAR=" should set an explicit empty value, not inherit.
            if !env.contains("=") {
                guard let val = ProcessInfo.processInfo.environment[env] else {
                    continue
                }
                env = "\(env)=\(val)"
            }
            envVar.append(env)
        }
        return envVar
    }

    public static func labels(_ rawLabels: [String]) throws -> [String: String] {
        var result: [String: String] = Dictionary(minimumCapacity: rawLabels.count)
        for label in rawLabels {
            if label.isEmpty {
                throw ContainerizationError(.invalidArgument, message: "label cannot be an empty string")
            }
            // Split on the first '=' only: a label value may itself contain
            // '=' (e.g. `--label rule=Host(`x`)&&Path(`/`)` or
            // `--label config=key=value`), matching `docker run --label`.
            let parts = label.split(separator: "=", maxSplits: 1)
            switch parts.count {
            case 1:
                result[String(parts[0])] = ""
            case 2:
                result[String(parts[0])] = String(parts[1])
            default:
                throw ContainerizationError(.invalidArgument, message: "invalid label format \(label)")
            }
        }
        return result
    }

    public static func process(
        arguments: [String],
        processFlags: Flags.Process,
        managementFlags: Flags.Management,
        config: ContainerizationOCI.ImageConfig?
    ) throws -> ProcessConfiguration {

        let imageEnvVars = config?.env ?? []
        let envvars = try Parser.allEnv(imageEnvs: imageEnvVars, envFiles: processFlags.envFile, envs: processFlags.env)

        let workingDir: String = {
            if let cwd = processFlags.cwd {
                return cwd
            }
            if let cwd = config?.workingDir {
                return cwd
            }
            return "/"
        }()

        let processArguments: [String]? = {
            var result: [String] = []
            let hasEntrypointOverride = managementFlags.entrypoint != nil
            if managementFlags.clearEntrypoint {
                // Keep the image command while explicitly omitting the image
                // entrypoint. This represents an OCI empty Entrypoint array.
            } else if let entrypoint = managementFlags.entrypoint {
                if !entrypoint.isEmpty {
                    result = [entrypoint]
                }
            } else if let entrypoint = config?.entrypoint, !entrypoint.isEmpty, entrypoint != [""] {
                result = entrypoint
            }
            if !arguments.isEmpty {
                result.append(contentsOf: arguments)
            } else {
                if let cmd = config?.cmd, !hasEntrypointOverride || managementFlags.clearEntrypoint, !cmd.isEmpty {
                    result.append(contentsOf: cmd)
                }
            }
            return result.count > 0 ? result : nil
        }()

        if managementFlags.clearEntrypoint, managementFlags.entrypoint != nil {
            throw ContainerizationError(.invalidArgument, message: "--clear-entrypoint cannot be combined with --entrypoint")
        }

        guard let commandToRun = processArguments, commandToRun.count > 0 else {
            throw ContainerizationError(.invalidArgument, message: "command/entrypoint not specified for container process")
        }

        let defaultUser: ProcessConfiguration.User = {
            if let u = config?.user {
                return .raw(userString: u)
            }
            return .id(uid: 0, gid: 0)
        }()

        let (user, additionalGroups) = Parser.user(
            user: processFlags.user, uid: processFlags.uid,
            gid: processFlags.gid, defaultUser: defaultUser)

        let rlimits = try Parser.rlimits(processFlags.ulimits)
        let requestedGroups = try Parser.supplementalGroups(processFlags.groupAdd)

        return .init(
            executable: commandToRun[0],
            arguments: [String](commandToRun.dropFirst()),
            environment: envvars,
            workingDirectory: workingDir,
            terminal: processFlags.tty,
            user: user,
            supplementalGroups: (additionalGroups + requestedGroups.ids).dedupe(),
            supplementalGroupNames: requestedGroups.names,
            rlimits: rlimits,
            oomScoreAdj: processFlags.oomScoreAdj,
            privileged: processFlags.privileged,
            noNewPrivileges: try securityOptions(managementFlags.securityOpts).noNewPrivileges
        )
    }

    // MARK: Mounts

    public static let mountTypes = [
        "virtiofs",
        "bind",
        "tmpfs",
        "volume",
        "image",
    ]

    public static let defaultDirectives = ["type": "virtiofs"]

    public static func tmpfsMounts(_ mounts: [String]) throws -> [Filesystem] {
        var result: [Filesystem] = []
        result.reserveCapacity(mounts.count)
        var seenDestinations: Set<String> = []

        for tmpfs in mounts {
            let parts = tmpfs.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let destination = String(parts[0])
            let options = parts.count == 2 ? String(parts[1]).split(separator: ",").map(String.init) : []

            if destination.isEmpty {
                throw ContainerizationError(.invalidArgument, message: "mount destination cannot be empty")
            }

            let filePath = FilePath(destination)
            guard filePath.isAbsolute else {
                throw ContainerizationError(.invalidArgument, message: "\(destination) is not an absolute path")
            }

            let normalizedDest = filePath.lexicallyNormalized().string
            if seenDestinations.contains(normalizedDest) {
                continue
            }
            seenDestinations.insert(normalizedDest)

            let fs = Filesystem.tmpfs(destination: destination, options: options)
            try validateMount(.filesystem(fs))
            result.append(fs)
        }
        return result
    }

    public static func mounts(_ rawMounts: [String], relativeTo basePath: URL? = nil) throws -> [VolumeOrFilesystem] {
        let rawMounts = rawMounts.dedupe()
        var mounts: [VolumeOrFilesystem] = []
        mounts.reserveCapacity(rawMounts.count)
        for mount in rawMounts {
            let m = try Parser.mount(mount, relativeTo: basePath)
            try validateMount(m)
            mounts.append(m)
        }
        return mounts
    }

    public static func mount(_ mount: String, relativeTo basePath: URL? = nil) throws -> VolumeOrFilesystem {
        let parts = mount.split(separator: ",")
        if parts.count == 0 {
            throw ContainerizationError(.invalidArgument, message: "invalid mount format: \(mount)")
        }
        var directives = defaultDirectives
        for part in parts {
            let keyVal = part.split(separator: "=", maxSplits: 1)
            guard let rawKey = keyVal.first else {
                throw ContainerizationError(.invalidArgument, message: "invalid mount directive '\(part)' in \(mount)")
            }
            var key = String(rawKey)
            var skipValue = false
            switch key {
            case "type", "size", "mode", "uid", "gid", "volume-subpath", "image-subpath":
                break
            case "source", "src":
                key = "source"
            case "destination", "dst", "target":
                key = "destination"
            case "readonly", "ro":
                key = "ro"
                skipValue = true
            default:
                throw ContainerizationError(.invalidArgument, message: "unknown directive \(key) when parsing mount \(mount)")
            }
            var value = ""
            if !skipValue {
                if keyVal.count != 2 {
                    throw ContainerizationError(.invalidArgument, message: "invalid directive format missing value \(part) in \(mount)")
                }
                value = String(keyVal[1])
            }
            directives[key] = value
        }

        var fs = Filesystem()
        var isVolume = false
        var isImage = false
        var volumeName = ""
        var volumeSubpath: String?
        var imageReference = ""
        var imageSubpath: String?
        for (key, val) in directives {
            var val = val
            let type = directives["type"] ?? ""

            switch key {
            case "type":
                if val == "bind" {
                    val = "virtiofs"
                }
                switch val {
                case "virtiofs":
                    fs.type = Filesystem.FSType.virtiofs
                case "tmpfs":
                    fs.type = Filesystem.FSType.tmpfs
                    fs.source = "tmpfs"
                case "volume":
                    isVolume = true
                case "image":
                    isImage = true
                default:
                    throw ContainerizationError(.invalidArgument, message: "unsupported mount type \(val)")
                }

            case "ro":
                fs.options.append("ro")
            case "size":
                if type != "tmpfs" {
                    throw ContainerizationError(.invalidArgument, message: "unsupported option size for \(type) mount")
                }
                var overflow: Bool
                var memory = try Parser.memoryStringAsMiB(val)
                (memory, overflow) = memory.multipliedReportingOverflow(by: 1024 * 1024)
                if overflow {
                    throw ContainerizationError(.invalidArgument, message: "overflow encountered when parsing memory string: \(val)")
                }
                let s = "size=\(memory)"
                fs.options.append(s)
            case "mode":
                if type != "tmpfs" {
                    throw ContainerizationError(.invalidArgument, message: "unsupported option mode for \(type) mount")
                }
                let s = "mode=\(val)"
                fs.options.append(s)
            case "uid", "gid":
                guard let value = UInt32(val) else {
                    throw ContainerizationError(.invalidArgument, message: "invalid \(key) value \(val) for \(type) mount")
                }
                if fs.fileOwnership == nil {
                    fs.fileOwnership = .init()
                }
                if key == "uid" {
                    fs.fileOwnership?.uid = value
                } else {
                    fs.fileOwnership?.gid = value
                }
            case "volume-subpath":
                guard type == "volume" else {
                    throw ContainerizationError(.invalidArgument, message: "volume-subpath is only supported for volume mounts")
                }
                guard !val.isEmpty else {
                    throw ContainerizationError(.invalidArgument, message: "volume-subpath cannot be empty")
                }
                volumeSubpath = val
            case "image-subpath":
                guard type == "image" else {
                    throw ContainerizationError(.invalidArgument, message: "image-subpath is only supported for image mounts")
                }
                guard !val.isEmpty else {
                    throw ContainerizationError(.invalidArgument, message: "image-subpath cannot be empty")
                }
                imageSubpath = val
            case "source":
                switch type {
                case "virtiofs", "bind":
                    // For bind mounts, resolve both absolute and relative paths
                    let url = basePath?.appending(path: val).standardizedFileURL ?? URL(filePath: val)
                    let absolutePath = url.absoluteURL.path

                    guard FileManager.default.fileExists(atPath: absolutePath) else {
                        throw ContainerizationError(.invalidArgument, message: "path '\(val)' does not exist")
                    }
                    fs.source = absolutePath
                case "volume":
                    // For volume mounts, validate as volume name
                    guard VolumeStorage.isValidVolumeName(val) else {
                        throw ContainerizationError(.invalidArgument, message: "invalid volume name '\(val)': must match \(VolumeStorage.volumeNamePattern)")
                    }

                    // This is a named volume
                    volumeName = val
                    fs.source = val
                case "image":
                    guard !val.isEmpty else {
                        throw ContainerizationError(.invalidArgument, message: "image mount source cannot be empty")
                    }
                    imageReference = val
                case "tmpfs":
                    throw ContainerizationError(.invalidArgument, message: "cannot specify source for tmpfs mount")
                default:
                    throw ContainerizationError(.invalidArgument, message: "unknown mount type \(type)")
                }
            case "destination":
                fs.destination = val
            default:
                throw ContainerizationError(.invalidArgument, message: "unknown mount directive \(key)")
            }
        }

        if fs.fileOwnership != nil {
            guard directives["type"] == "bind" else {
                throw ContainerizationError(.invalidArgument, message: "ownership is only supported for bind mounts")
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: fs.source)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw ContainerizationError(.invalidArgument, message: "ownership requires a regular-file bind source")
            }
        }

        guard isVolume || isImage else {
            return .filesystem(fs)
        }

        if isImage {
            guard !imageReference.isEmpty else {
                throw ContainerizationError(.invalidArgument, message: "image mount requires a source image")
            }
            if !fs.options.contains("ro") {
                fs.options.append("ro")
            }
            return .image(
                ParsedImageMount(
                    reference: imageReference,
                    destination: fs.destination,
                    options: fs.options,
                    subpath: imageSubpath
                ))
        }

        // If it's a volume type but no source was provided, create an anonymous volume
        let isAnonymous = volumeName.isEmpty
        if isAnonymous {
            volumeName = VolumeStorage.generateAnonymousVolumeName()
        }

        return .volume(
            ParsedVolume(
                name: volumeName,
                destination: fs.destination,
                options: fs.options,
                subpath: volumeSubpath,
                isAnonymous: isAnonymous
            ))
    }

    public static func volumes(_ rawVolumes: [String], relativeTo basePath: URL? = nil) throws -> [VolumeOrFilesystem] {
        var mounts: [VolumeOrFilesystem] = []
        mounts.reserveCapacity(rawVolumes.count)
        for volume in rawVolumes {
            let m = try Parser.volume(volume, relativeTo: basePath)
            try Parser.validateMount(m)
            mounts.append(m)
        }
        return mounts
    }

    public static func volume(_ volume: String, relativeTo basePath: URL? = nil) throws -> VolumeOrFilesystem {
        var vol = volume
        vol.trimLeft(char: ":")

        let parts = vol.split(separator: ":")
        switch parts.count {
        case 1:
            // Anonymous volume: -v /path
            // Generate a random name for the anonymous volume
            let anonymousName = VolumeStorage.generateAnonymousVolumeName()
            let destination = String(parts[0])
            let options: [String] = []

            return .volume(
                ParsedVolume(
                    name: anonymousName,
                    destination: destination,
                    options: options,
                    isAnonymous: true
                ))
        case 2, 3:
            let src = String(parts[0])
            let dst = String(parts[1])

            // Check if it's a filesystem path (absolute, or relative like ".", "..", "./foo", "../foo")
            guard src.contains("/") || src == "." || src == ".." else {
                // Named volume - validate name syntax only
                guard VolumeStorage.isValidVolumeName(src) else {
                    throw ContainerizationError(.invalidArgument, message: "invalid volume name '\(src)': must match \(VolumeStorage.volumeNamePattern)")
                }

                // This is a named volume
                let options = parts.count == 3 ? parts[2].split(separator: ",").map { String($0) } : []
                return .volume(
                    ParsedVolume(
                        name: src,
                        destination: dst,
                        options: options
                    ))
            }
            let url = basePath?.appending(path: src).standardizedFileURL ?? URL(filePath: src)
            let absolutePath = url.absoluteURL.path

            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: absolutePath, isDirectory: &isDirectory) else {
                throw ContainerizationError(.invalidArgument, message: "path '\(src)' does not exist")
            }

            // This is a filesystem mount
            var fs = Filesystem.virtiofs(
                source: URL(fileURLWithPath: absolutePath).absolutePath(),
                destination: dst,
                options: []
            )
            if parts.count == 3 {
                fs.options = parts[2].split(separator: ",").map { String($0) }
            }
            return .filesystem(fs)
        default:
            throw ContainerizationError(.invalidArgument, message: "invalid volume format \(volume)")
        }
    }

    public static func validMountType(_ type: String) -> Bool {
        mountTypes.contains(type)
    }

    public static func validateMount(_ mount: VolumeOrFilesystem) throws {
        switch mount {
        case .filesystem(let fs):
            if !fs.isTmpfs {
                if !fs.source.isAbsolutePath() {
                    throw ContainerizationError(
                        .invalidArgument, message: "\(fs.source) is not an absolute path on the host")
                }
                if !FileManager.default.fileExists(atPath: fs.source) {
                    throw ContainerizationError(.invalidArgument, message: "file path '\(fs.source)' does not exist")
                }
            }

            if fs.destination.isEmpty {
                throw ContainerizationError(.invalidArgument, message: "mount destination cannot be empty")
            }
            guard FilePath(fs.destination).isAbsolute else {
                throw ContainerizationError(.invalidArgument, message: "\(fs.destination) is not an absolute path")
            }
        case .volume(let vol):
            if vol.destination.isEmpty {
                throw ContainerizationError(.invalidArgument, message: "volume destination cannot be empty")
            }
            guard FilePath(vol.destination).isAbsolute else {
                throw ContainerizationError(.invalidArgument, message: "\(vol.destination) is not an absolute path")
            }
        case .image(let image):
            if image.reference.isEmpty {
                throw ContainerizationError(.invalidArgument, message: "image mount source cannot be empty")
            }
            if image.destination.isEmpty {
                throw ContainerizationError(.invalidArgument, message: "image mount destination cannot be empty")
            }
        // Volume name validation already done during parsing
        }
    }

    /// Parse --publish-port arguments into PublishPort objects
    /// The format of each argument is `[host-ip:]host-port:container-port[/protocol]`
    /// (e.g., "127.0.0.1:8080:80/tcp")
    /// host-port and container-port can be ranges (e.g., "127.0.0.1:3456-4567:3456-4567/tcp`
    ///
    /// - Parameter rawPublishPorts: Array of port arguments
    /// - Returns: Array of PublishPort objects
    /// - Throws: ContainerizationError if parsing fails
    public static func publishPorts(_ rawPublishPorts: [String]) throws -> [PublishPort] {
        var publishPorts: [PublishPort] = []
        publishPorts.reserveCapacity(rawPublishPorts.count)

        // Process each raw port string
        for socket in rawPublishPorts {
            let publishPort = try Parser.publishPort(socket)
            publishPorts.append(publishPort)
        }
        return publishPorts
    }

    /// Parse `--expose` arguments into canonical container metadata strings.
    ///
    /// Exposed ports do not open a host listener. They describe ports available
    /// to peers on the container's configured network.
    public static func exposedPorts(_ rawExposedPorts: [String]) throws -> [String] {
        try Array(Set(rawExposedPorts.map(exposedPort))).sorted()
    }

    /// Parse one `--expose` argument in `port[-port][/protocol]` form.
    public static func exposedPort(_ portText: String) throws -> String {
        let parts = portText.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count <= 2, let portRange = parts.first, !portRange.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "invalid expose value: \(portText)")
        }

        let protocolName: String
        if parts.count == 2 {
            guard !parts[1].isEmpty else {
                throw ContainerizationError(.invalidArgument, message: "invalid expose protocol: \(portText)")
            }
            protocolName = parts[1].lowercased()
            guard protocolName == "tcp" || protocolName == "udp" else {
                throw ContainerizationError(.invalidArgument, message: "invalid expose protocol: \(protocolName)")
            }
        } else {
            protocolName = "tcp"
        }

        let bounds = portRange.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count <= 2,
            let startText = bounds.first,
            let start = UInt16(startText),
            start > 0
        else {
            throw ContainerizationError(.invalidArgument, message: "invalid expose port: \(portRange)")
        }
        let end: UInt16
        if bounds.count == 2 {
            guard let endText = bounds.last,
                let parsedEnd = UInt16(endText),
                parsedEnd > 0,
                start <= parsedEnd
            else {
                throw ContainerizationError(.invalidArgument, message: "invalid expose port range: \(portRange)")
            }
            end = parsedEnd
        } else {
            end = start
        }

        let canonicalRange = start == end ? "\(start)" : "\(start)-\(end)"
        return protocolName == "tcp" ? canonicalRange : "\(canonicalRange)/\(protocolName)"
    }

    // Parse a single `--publish-port` argument into a `PublishPort`.
    public static func publishPort(_ portText: String) throws -> PublishPort {
        let publishPortRegex = #/((\[(?<ipv6>[^\]]*)\]|(?<ipv4>[^:].*)):)?(?<hostPort>[^:].*):(?<containerPort>[^:/]*)(/(?<proto>.*))?/#
        guard let match = try publishPortRegex.wholeMatch(in: portText) else {
            throw ContainerizationError(.invalidArgument, message: "invalid publish value: \(portText)")
        }

        let proto: PublishProtocol
        let protoText = match.proto?.lowercased() ?? "tcp"
        switch protoText {
        case "tcp":
            proto = .tcp
        case "udp":
            proto = .udp
        default:
            throw ContainerizationError(.invalidArgument, message: "invalid publish protocol: \(protoText)")
        }

        let hostAddress: IPAddress
        if let ipv6 = match.ipv6, !ipv6.isEmpty {
            guard let address = try? IPAddress(String(ipv6)), case .v6 = address else {
                throw ContainerizationError(.invalidArgument, message: "invalid publish IPv6 address: \(portText)")
            }
            hostAddress = address
        } else if let ipv4 = match.ipv4, !ipv4.isEmpty {
            guard let address = try? IPAddress(String(ipv4)), case .v4 = address else {
                throw ContainerizationError(.invalidArgument, message: "invalid publish IPv4 address: \(portText)")
            }
            hostAddress = address
        } else {
            hostAddress = try IPAddress("0.0.0.0")
        }

        let hostPortText = match.hostPort
        let containerPortText = match.containerPort
        let hostPortRangeStart: UInt16
        let hostPortRangeEnd: UInt16
        let containerPortRangeStart: UInt16
        let containerPortRangeEnd: UInt16

        let hostPortParts = hostPortText.split(separator: "-")
        switch hostPortParts.count {
        case 1:
            guard let start = UInt16(hostPortParts[0]) else {
                throw ContainerizationError(.invalidArgument, message: "invalid publish host port: \(hostPortText)")
            }
            hostPortRangeStart = start
            hostPortRangeEnd = start
        case 2:
            guard let start = UInt16(hostPortParts[0]) else {
                throw ContainerizationError(.invalidArgument, message: "invalid publish host port: \(hostPortText)")
            }

            guard let end = UInt16(hostPortParts[1]) else {
                throw ContainerizationError(.invalidArgument, message: "invalid publish host port: \(hostPortText)")
            }

            hostPortRangeStart = start
            hostPortRangeEnd = end
        default:
            throw ContainerizationError(.invalidArgument, message: "invalid publish host port: \(hostPortText)")
        }

        let containerPortParts = containerPortText.split(separator: "-")
        switch containerPortParts.count {
        case 1:
            guard let start = UInt16(containerPortParts[0]) else {
                throw ContainerizationError(.invalidArgument, message: "invalid publish container port: \(containerPortText)")
            }

            containerPortRangeStart = start
            containerPortRangeEnd = start
        case 2:
            guard let start = UInt16(containerPortParts[0]) else {
                throw ContainerizationError(.invalidArgument, message: "invalid publish container port: \(containerPortText)")
            }

            guard let end = UInt16(containerPortParts[1]) else {
                throw ContainerizationError(.invalidArgument, message: "invalid publish container port: \(containerPortText)")
            }

            containerPortRangeStart = start
            containerPortRangeEnd = end
        default:
            throw ContainerizationError(.invalidArgument, message: "invalid publish container port: \(containerPortText)")
        }

        guard hostPortRangeStart >= 1,
            hostPortRangeStart <= hostPortRangeEnd
        else {
            throw ContainerizationError(.invalidArgument, message: "invalid publish host port range: \(hostPortText)")
        }

        guard containerPortRangeStart >= 1,
            containerPortRangeStart <= containerPortRangeEnd
        else {
            throw ContainerizationError(.invalidArgument, message: "invalid publish container port range: \(containerPortText)")
        }

        let hostCount = hostPortRangeEnd - hostPortRangeStart + 1
        let containerCount = containerPortRangeEnd - containerPortRangeStart + 1

        guard hostCount == containerCount else {
            throw ContainerizationError(.invalidArgument, message: "publish host and container port counts are not equal: \(hostPortText):\(containerPortText)")
        }

        return try PublishPort(
            hostAddress: hostAddress,
            hostPort: hostPortRangeStart,
            containerPort: containerPortRangeStart,
            proto: proto,
            count: hostCount
        )
    }

    /// Parse --publish-socket arguments into PublishSocket objects
    /// The format of each argument is `host_path:container_path`
    /// (e.g., "/tmp/docker.sock:/var/run/docker.sock")
    ///
    /// - Parameter rawPublishSockets: Array of socket arguments
    /// - Returns: Array of PublishSocket objects
    /// - Throws: ContainerizationError if parsing fails or a path is invalid
    public static func publishSockets(_ rawPublishSockets: [String]) throws -> [PublishSocket] {
        var sockets: [PublishSocket] = []
        sockets.reserveCapacity(rawPublishSockets.count)

        // Process each raw socket string
        for socket in rawPublishSockets {
            let parsedSocket = try Parser.publishSocket(socket)
            sockets.append(parsedSocket)
        }
        return sockets
    }

    // Parse a single `--publish-socket`` argument into a `PublishSocket`.
    public static func publishSocket(_ socketText: String) throws -> PublishSocket {
        // The host path may itself contain ':' (e.g. a timestamped filename),
        // so split on the LAST ':' rather than requiring exactly one. The
        // container path is always a simple absolute path and is validated
        // as such below, mirroring the approach used for `container cp` path
        // references.
        if let colon = socketText.lastIndex(of: ":") {
            // Extract host and container paths
            let hostPath = String(socketText[..<colon])
            let containerPath = String(socketText[socketText.index(after: colon)...])

            if hostPath.isEmpty {
                throw ContainerizationError(
                    .invalidArgument, message: "host socket path cannot be empty")
            }
            if containerPath.isEmpty {
                throw ContainerizationError(
                    .invalidArgument, message: "container socket path cannot be empty")
            }
            guard FilePath(containerPath).isAbsolute else {
                throw ContainerizationError(
                    .invalidArgument, message: "containerPath must be absolute: \(containerPath)")
            }

            let absoluteHostPath = FilePathOps.absolutePath(FilePath(hostPath))

            if FileManager.default.fileExists(atPath: absoluteHostPath.string) {
                do {
                    let attrs = try FileManager.default.attributesOfItem(atPath: absoluteHostPath.string)
                    if let fileType = attrs[.type] as? FileAttributeType, fileType == .typeSocket {
                        throw ContainerizationError(
                            .invalidArgument,
                            message: "host socket \(absoluteHostPath) already exists and may be in use")
                    }
                    if let fileType = attrs[.type] as? FileAttributeType, fileType == .typeDirectory {
                        throw ContainerizationError(
                            .invalidArgument,
                            message: "host socket path \(absoluteHostPath) is a directory")
                    }
                    // If it exists but is not a socket, we can remove it and create socket
                    try FileManager.default.removeItem(atPath: absoluteHostPath.string)
                } catch let error as ContainerizationError {
                    throw error
                } catch {
                    // For other file system errors, continue with creation
                }
            }

            let hostDir = absoluteHostPath.removingLastComponent()
            if !FileManager.default.fileExists(atPath: hostDir.string) {
                try FileManager.default.createDirectory(
                    atPath: hostDir.string, withIntermediateDirectories: true)
            }

            return try PublishSocket(
                containerPath: FilePath(containerPath),
                hostPath: absoluteHostPath,
                permissions: nil
            )
        }

        throw ContainerizationError(
            .invalidArgument,
            message:
                "invalid publish-socket format \(socketText). Expected: host_path:container_path")
    }

    // MARK: Networks

    /// Parsed network attachment with optional properties
    public struct ParsedNetwork {
        public let name: String
        public let aliases: [String]
        public let scopedDNSAliases: [String: String]
        public let macAddress: String?
        public let mtu: UInt32?
        public let guestInterfaceName: String?
        public let additionalIPAddresses: [CIDR]
        public let requestedIPv4Address: IPv4Address?
        public let requestedIPv6Address: IPv6Address?

        public init(
            name: String,
            aliases: [String] = [],
            scopedDNSAliases: [String: String] = [:],
            macAddress: String? = nil,
            mtu: UInt32? = nil,
            guestInterfaceName: String? = nil,
            additionalIPAddresses: [CIDR] = [],
            requestedIPv4Address: IPv4Address? = nil,
            requestedIPv6Address: IPv6Address? = nil
        ) {
            self.name = name
            self.aliases = aliases
            self.scopedDNSAliases = scopedDNSAliases
            self.macAddress = macAddress
            self.mtu = mtu
            self.guestInterfaceName = guestInterfaceName
            self.additionalIPAddresses = additionalIPAddresses
            self.requestedIPv4Address = requestedIPv4Address
            self.requestedIPv6Address = requestedIPv6Address
        }
    }

    /// Parse network attachment with optional properties
    /// Format: network_name[,alias=NAME][,dns-alias=ALIAS:TARGET][,mac=XX:XX:XX:XX:XX:XX][,mtu=VALUE][,interface=NAME][,address=IP[/PREFIX]][,ip=IPv4][,ip6=IPv6]
    /// Example: "backend,alias=api,dns-alias=database:db,mac=02:42:ac:11:00:02,mtu=1500,interface=backend0,ip=198.51.100.8,ip6=2001:db8::8"
    public static func network(_ networkSpec: String) throws -> ParsedNetwork {
        guard !networkSpec.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "network specification cannot be empty")
        }

        let parts = networkSpec.split(separator: ",", omittingEmptySubsequences: false)

        guard !parts.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "network specification cannot be empty")
        }

        let networkName = String(parts[0])
        if networkName.isEmpty {
            throw ContainerizationError(.invalidArgument, message: "network name cannot be empty")
        }

        var aliases: [String] = []
        var scopedDNSAliases: [String: String] = [:]
        var macAddress: String?
        var mtu: UInt32?
        var guestInterfaceName: String?
        var additionalIPAddresses: [CIDR] = []
        var requestedIPv4Address: IPv4Address?
        var requestedIPv6Address: IPv6Address?

        // Parse properties if any
        for part in parts.dropFirst() {
            let keyVal = part.split(separator: "=", maxSplits: 2, omittingEmptySubsequences: false)

            let key: String
            let value: String

            guard keyVal.count == 2 else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "invalid property format '\(part)' in network specification '\(networkSpec)'"
                )
            }
            key = String(keyVal[0])
            value = String(keyVal[1])

            switch key {
            case "alias":
                let alias: String
                do {
                    alias = try DNSMatchRule(value).description
                } catch {
                    throw ContainerizationError(.invalidArgument, message: "invalid alias '\(value)': \(error)")
                }
                if !aliases.contains(alias) {
                    aliases.append(alias)
                }
            case "dns-alias":
                let mapping = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard mapping.count == 2,
                    let alias = try hostname(String(mapping[0]), option: "network DNS alias"),
                    let target = try hostname(String(mapping[1]), option: "network DNS alias target")
                else {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "invalid network DNS alias '\(value)': expected ALIAS:TARGET"
                    )
                }
                let canonicalAlias = alias.lowercased()
                if let existing = scopedDNSAliases[canonicalAlias] {
                    guard existing.caseInsensitiveCompare(target) == .orderedSame else {
                        throw ContainerizationError(
                            .invalidArgument,
                            message: "network DNS alias '\(alias)' maps to both '\(existing)' and '\(target)'"
                        )
                    }
                    continue
                }
                scopedDNSAliases[canonicalAlias] = target
            case "mac":
                if value.isEmpty {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "mac address value cannot be empty"
                    )
                }
                macAddress = value
            case "mtu":
                guard let mtuValue = UInt32(value), mtuValue >= 1280, mtuValue <= 65535 else {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "invalid mtu value '\(value)': must be between 1280 and 65535"
                    )
                }
                mtu = mtuValue
            case "interface":
                guard !value.isEmpty else {
                    throw ContainerizationError(.invalidArgument, message: "interface name value cannot be empty")
                }
                guestInterfaceName = value
            case "address":
                additionalIPAddresses.append(try networkAddress(value))
            case "ip":
                requestedIPv4Address = try networkIPv4Address(value)
            case "ip6":
                requestedIPv6Address = try networkIPv6Address(value)
            default:
                throw ContainerizationError(
                    .invalidArgument,
                    message: "unknown network property '\(key)'. Available properties: address, alias, dns-alias, ip, ip6, mac, mtu, interface"
                )
            }
        }

        return ParsedNetwork(
            name: networkName,
            aliases: aliases,
            scopedDNSAliases: scopedDNSAliases,
            macAddress: macAddress,
            mtu: mtu,
            guestInterfaceName: guestInterfaceName,
            additionalIPAddresses: additionalIPAddresses,
            requestedIPv4Address: requestedIPv4Address,
            requestedIPv6Address: requestedIPv6Address
        )
    }

    private static func networkIPv4Address(_ value: String) throws -> IPv4Address {
        guard !value.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "network IPv4 address value cannot be empty")
        }
        do {
            let address = try IPv4Address(value)
            guard !address.isUnspecified else {
                throw ContainerizationError(.invalidArgument, message: "network IPv4 address must not be unspecified")
            }
            return address
        } catch {
            throw ContainerizationError(
                .invalidArgument,
                message: "invalid network IPv4 address '\(value)': expected an IPv4 address without a CIDR prefix"
            )
        }
    }

    private static func networkIPv6Address(_ value: String) throws -> IPv6Address {
        guard !value.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "network IPv6 address value cannot be empty")
        }
        do {
            let address = try IPv6Address(value)
            guard address.zone == nil else {
                throw ContainerizationError(.invalidArgument, message: "network IPv6 address must not include a zone identifier")
            }
            guard !address.isUnspecified else {
                throw ContainerizationError(.invalidArgument, message: "network IPv6 address must not be unspecified")
            }
            return address
        } catch let error as ContainerizationError {
            throw error
        } catch {
            throw ContainerizationError(
                .invalidArgument,
                message: "invalid network IPv6 address '\(value)': expected an IPv6 address without a CIDR prefix"
            )
        }
    }

    private static func networkAddress(_ value: String) throws -> CIDR {
        guard !value.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "network address value cannot be empty")
        }

        do {
            if value.contains("/") {
                return try CIDR(value)
            }

            switch try IPAddress(value) {
            case .v4:
                return try CIDR("\(value)/16")
            case .v6:
                return try CIDR("\(value)/64")
            }
        } catch {
            throw ContainerizationError(
                .invalidArgument,
                message: "invalid network address '\(value)': expected an IPv4 or IPv6 address with an optional CIDR prefix"
            )
        }
    }

    // MARK: DNS

    public static func isValidDomainName(_ name: String) -> Bool {
        guard !name.isEmpty && name.count <= 255 else {
            return false
        }
        return name.components(separatedBy: ".").allSatisfy { Self.isValidDomainNameLabel($0) }
    }

    public static func isValidDomainNameLabel(_ label: String) -> Bool {
        guard !label.isEmpty && label.count <= 63 else {
            return false
        }
        let pattern = #/^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/#
        return !label.ranges(of: pattern).isEmpty
    }

    private static let ulimitNameToRlimit: [String: String] = [
        "core": "RLIMIT_CORE",
        "cpu": "RLIMIT_CPU",
        "data": "RLIMIT_DATA",
        "fsize": "RLIMIT_FSIZE",
        "locks": "RLIMIT_LOCKS",
        "memlock": "RLIMIT_MEMLOCK",
        "msgqueue": "RLIMIT_MSGQUEUE",
        "nice": "RLIMIT_NICE",
        "nofile": "RLIMIT_NOFILE",
        "nproc": "RLIMIT_NPROC",
        "rss": "RLIMIT_RSS",
        "rtprio": "RLIMIT_RTPRIO",
        "rttime": "RLIMIT_RTTIME",
        "sigpending": "RLIMIT_SIGPENDING",
        "stack": "RLIMIT_STACK",
    ]

    /// Parse ulimit specifications into Rlimit objects
    /// Format: <type>=<soft>[:<hard>]
    /// Examples:
    ///   - nofile=1024:2048  (soft=1024, hard=2048)
    ///   - nofile=1024       (soft=hard=1024)
    ///   - nofile=unlimited  (soft=hard=UINT64_MAX)
    ///   - nofile=1024:unlimited (soft=1024, hard=UINT64_MAX)
    public static func rlimits(_ rawUlimits: [String]) throws -> [ProcessConfiguration.Rlimit] {
        var rlimits: [ProcessConfiguration.Rlimit] = []
        rlimits.reserveCapacity(rawUlimits.count)
        var seenTypes: Set<String> = []

        for ulimit in rawUlimits {
            let rlimit = try Parser.rlimit(ulimit)
            if seenTypes.contains(rlimit.limit) {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "duplicate ulimit type: \(ulimit.split(separator: "=").first ?? "")"
                )
            }
            seenTypes.insert(rlimit.limit)
            rlimits.append(rlimit)
        }

        return rlimits
    }

    /// Parse a single ulimit specification
    public static func rlimit(_ ulimit: String) throws -> ProcessConfiguration.Rlimit {
        let parts = ulimit.split(separator: "=", maxSplits: 1)
        guard parts.count == 2 else {
            throw ContainerizationError(
                .invalidArgument,
                message: "invalid ulimit format '\(ulimit)': expected <type>=<soft>[:<hard>]"
            )
        }

        let typeName = String(parts[0]).lowercased()
        let valuesPart = String(parts[1])

        guard let rlimitType = ulimitNameToRlimit[typeName] else {
            let validTypes = ulimitNameToRlimit.keys.sorted().joined(separator: ", ")
            throw ContainerizationError(
                .invalidArgument,
                message: "unsupported ulimit type '\(typeName)': valid types are \(validTypes)"
            )
        }

        let valueParts = valuesPart.split(separator: ":", maxSplits: 1)
        let soft: UInt64
        let hard: UInt64

        switch valueParts.count {
        case 1:
            // Single value: use for both soft and hard
            soft = try parseRlimitValue(String(valueParts[0]), typeName: typeName)
            hard = soft
        case 2:
            // Two values: soft:hard
            soft = try parseRlimitValue(String(valueParts[0]), typeName: typeName)
            hard = try parseRlimitValue(String(valueParts[1]), typeName: typeName)
        default:
            throw ContainerizationError(
                .invalidArgument,
                message: "invalid ulimit format '\(ulimit)': expected <type>=<soft>[:<hard>]"
            )
        }

        if soft > hard {
            throw ContainerizationError(
                .invalidArgument,
                message: "ulimit '\(typeName)' soft limit (\(soft)) cannot exceed hard limit (\(hard))"
            )
        }

        return ProcessConfiguration.Rlimit(limit: rlimitType, soft: soft, hard: hard)
    }

    private static func parseRlimitValue(_ value: String, typeName: String) throws -> UInt64 {
        let trimmed = value.trimmingCharacters(in: .whitespaces).lowercased()

        if trimmed == "unlimited" || trimmed == "-1" {
            return UInt64.max
        }

        guard let parsed = UInt64(trimmed) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "invalid ulimit value '\(value)' for '\(typeName)': must be a non-negative integer or 'unlimited'"
            )
        }

        return parsed
    }

    // MARK: Security and capabilities

    /// Generic security controls that change the OCI process or filesystem
    /// configuration in the Linux guest.
    public struct SecurityOptions: Equatable, Sendable {
        /// Prevent an executable from gaining new privileges.
        public var noNewPrivileges = false
        /// Disable the OCI masked and read-only system paths.
        public var unconfinedSystemPaths = false
    }

    /// Parses supported security options. Both `:` and `=` separators are
    /// accepted so callers can use Compose-compatible or command-line forms.
    public static func securityOptions(_ options: [String]) throws -> SecurityOptions {
        var result = SecurityOptions()

        for option in options {
            let separator: Character
            if option.contains(":") {
                separator = ":"
            } else if option.contains("=") {
                separator = "="
            } else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "invalid --security-opt '\(option)'; expected name:value or name=value"
                )
            }

            let parts = option.split(separator: separator, maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "invalid --security-opt '\(option)'; expected name:value or name=value"
                )
            }

            switch (parts[0], parts[1]) {
            case ("no-new-privileges", "true"):
                result.noNewPrivileges = true
            case ("no-new-privileges", "false"):
                result.noNewPrivileges = false
            case ("systempaths", "unconfined"):
                result.unconfinedSystemPaths = true
            case ("no-new-privileges", _):
                throw ContainerizationError(
                    .invalidArgument,
                    message: "invalid --security-opt '\(option)'; no-new-privileges value must be true or false"
                )
            case ("systempaths", _):
                throw ContainerizationError(
                    .invalidArgument,
                    message: "invalid --security-opt '\(option)'; systempaths value must be unconfined"
                )
            default:
                throw ContainerizationError(
                    .unsupported,
                    message: "unsupported --security-opt '\(option)'; supported options are no-new-privileges:true|false and systempaths:unconfined"
                )
            }
        }

        return result
    }

    /// Returns the no-new-privileges control from supported security options.
    public static func noNewPrivileges(_ options: [String]) throws -> Bool {
        try securityOptions(options).noNewPrivileges
    }

    /// Returns whether the default guest system-path confinement is disabled.
    public static func unconfinedSystemPaths(_ options: [String]) throws -> Bool {
        try securityOptions(options).unconfinedSystemPaths
    }

    /// Parse and validate --cap-add / --cap-drop arguments.
    /// Returns normalized uppercase CAP_* strings.
    public static func capabilities(capAdd: [String], capDrop: [String]) throws -> (capAdd: [String], capDrop: [String]) {
        var normalizedAdd: [String] = []
        normalizedAdd.reserveCapacity(capAdd.count)
        for cap in capAdd {
            let upper = cap.uppercased()
            if upper == "ALL" {
                normalizedAdd.append("ALL")
                continue
            }
            // Validate using CapabilityName from the containerization lib
            _ = try CapabilityName(rawValue: upper)
            // Normalize to CAP_ prefixed form
            let normalized = upper.hasPrefix("CAP_") ? upper : "CAP_\(upper)"
            normalizedAdd.append(normalized)
        }

        var normalizedDrop: [String] = []
        normalizedDrop.reserveCapacity(capDrop.count)
        for cap in capDrop {
            let upper = cap.uppercased()
            if upper == "ALL" {
                normalizedDrop.append("ALL")
                continue
            }
            _ = try CapabilityName(rawValue: upper)
            let normalized = upper.hasPrefix("CAP_") ? upper : "CAP_\(upper)"
            normalizedDrop.append(normalized)
        }

        return (normalizedAdd, normalizedDrop)
    }

    // MARK: Security paths

    /// Sentinel that clears all previously accumulated paths, including the runtime defaults.
    private static let pathResetSentinel = "NONE"

    /// Parse and validate --masked-path arguments.
    ///
    /// Values are processed in order on top of the runtime default set, so
    /// `--masked-path /foo` yields the defaults plus `/foo`. The `NONE` sentinel
    /// clears everything accumulated so far, including the defaults. A nil result
    /// means the flag was not supplied and the runtime defaults apply unchanged.
    public static func maskedPaths(_ values: [String]) throws -> [String]? {
        try pathOverrides(values, defaults: LinuxContainer.defaultMaskedPaths(), flagName: "masked-path")
    }

    /// Parse and validate --read-only-path arguments. Ordering, the `NONE`
    /// sentinel, and the nil result carry the same meaning as ``maskedPaths(_:)``.
    public static func readonlyPaths(_ values: [String]) throws -> [String]? {
        try pathOverrides(values, defaults: LinuxContainer.defaultReadonlyPaths(), flagName: "read-only-path")
    }

    /// Accumulate absolute paths on top of `defaults`, honoring the `NONE` reset
    /// sentinel and dropping duplicates while preserving first-occurrence order.
    private static func pathOverrides(_ values: [String], defaults: [String], flagName: String) throws -> [String]? {
        guard !values.isEmpty else {
            return nil
        }
        var paths = defaults
        var seen = Set(defaults)
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            if trimmed.uppercased() == pathResetSentinel {
                paths = []
                seen = []
                continue
            }
            guard trimmed.hasPrefix("/") else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "invalid path '\(value)' for --\(flagName): path must be absolute, or the \(pathResetSentinel) sentinel"
                )
            }
            // Strip trailing slashes, preserving the root path itself.
            var normalized = trimmed
            while normalized.count > 1 && normalized.hasSuffix("/") {
                normalized.removeLast()
            }
            if seen.insert(normalized).inserted {
                paths.append(normalized)
            }
        }
        return paths
    }

    // MARK: Miscellaneous

    public static func parseBool(string: String) -> Bool? {
        Parsers.parseBool(string: string)
    }
}
