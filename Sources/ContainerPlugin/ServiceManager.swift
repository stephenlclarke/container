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

import ContainerizationError
import Darwin
import Dispatch
import Foundation

public struct ServiceManager {
    enum RegistrationAction: Equatable {
        case register
        case reuse
        case replace
    }

    struct LaunchctlCommandResult: Equatable {
        let status: Int32
        let standardError: String
    }

    struct LaunchctlCommandTimeoutError: Error, Equatable {
        let args: [String]
        let timeoutSeconds: TimeInterval
    }

    typealias LaunchctlCommandRunner = ([String], TimeInterval?) throws -> LaunchctlCommandResult

    private static let deregistrationTimeoutSeconds: TimeInterval = 5
    private static let terminationGraceSeconds: TimeInterval = 1

    private static func runLaunchctlCommand(
        args: [String],
        timeoutSeconds: TimeInterval? = nil
    ) throws -> LaunchctlCommandResult {
        let launchctl = Foundation.Process()
        launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        launchctl.arguments = args

        let standardError = Pipe()
        launchctl.standardOutput = FileHandle.nullDevice
        launchctl.standardError = standardError

        let completion = DispatchSemaphore(value: 0)
        launchctl.terminationHandler = { _ in
            completion.signal()
        }
        try launchctl.run()

        if let timeoutSeconds {
            guard completion.wait(timeout: dispatchTimeout(seconds: timeoutSeconds)) == .success else {
                terminateTimedOutProcess(
                    launchctl,
                    completion: completion,
                    graceSeconds: terminationGraceSeconds
                )
                throw LaunchctlCommandTimeoutError(
                    args: args,
                    timeoutSeconds: timeoutSeconds
                )
            }
        } else {
            completion.wait()
        }

        let errorData = standardError.fileHandleForReading.readDataToEndOfFile()

        return LaunchctlCommandResult(
            status: launchctl.terminationStatus,
            standardError: String(data: errorData, encoding: .utf8) ?? ""
        )
    }

    private static func dispatchTimeout(seconds: TimeInterval) -> DispatchTime {
        let milliseconds = max(1, Int((seconds * 1_000).rounded(.up)))
        return .now() + .milliseconds(milliseconds)
    }

    private static func terminateTimedOutProcess(
        _ process: Foundation.Process,
        completion: DispatchSemaphore,
        graceSeconds: TimeInterval
    ) {
        guard process.isRunning else {
            return
        }
        process.terminate()
        guard completion.wait(timeout: dispatchTimeout(seconds: graceSeconds)) != .success,
            process.isRunning
        else {
            return
        }
        _ = Darwin.kill(process.processIdentifier, SIGKILL)
        _ = completion.wait(timeout: dispatchTimeout(seconds: graceSeconds))
    }

    /// Register a service by providing the path to a plist.
    ///
    /// A launchd label is global to its domain. Reusing a label from another
    /// application root would direct this installation to the previous helper,
    /// so replace only services whose plist path does not match this registration.
    public static func register(plistPath: String) throws {
        let label = try launchdLabel(inPlistAt: plistPath)
        let domain = try Self.getDomainString()
        let service = "\(domain)/\(label)"

        let loadedPath = try loadedPlistPath(fullServiceLabel: service)
        switch registrationAction(loadedPlistPath: loadedPath, expectedPlistPath: plistPath) {
        case .reuse:
            return
        case .replace:
            let args = ["bootout", service]
            let result = try deregister(
                fullServiceLabel: service,
                timeoutSeconds: deregistrationTimeoutSeconds,
                runner: runLaunchctlCommand
            )
            try validateLaunchctlSuccess(
                status: result.status,
                standardError: result.standardError,
                args: args
            )
        case .register:
            break
        }

        let args = ["bootstrap", domain, plistPath]
        let result = try runLaunchctlCommand(args: args)
        try validateLaunchctlSuccess(
            status: result.status,
            standardError: result.standardError,
            args: args
        )
    }

    static func registrationAction(loadedPlistPath: String?, expectedPlistPath: String) -> RegistrationAction {
        guard let loadedPlistPath else {
            return .register
        }
        guard canonicalPath(loadedPlistPath) == canonicalPath(expectedPlistPath) else {
            return .replace
        }
        return .reuse
    }

    static func plistPath(fromLaunchctlPrint output: String) -> String? {
        output
            .split(whereSeparator: \.isNewline)
            .lazy
            .compactMap { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("path = ") else {
                    return nil
                }
                return String(trimmed.dropFirst("path = ".count))
            }
            .first
    }

    static func validateLaunchctlSuccess(status: Int32, standardError: String = "", args: [String]) throws {
        guard status == 0 else {
            let diagnostic = standardError.trimmingCharacters(in: .whitespacesAndNewlines)
            let diagnosticSuffix = diagnostic.isEmpty ? "" : ": \(diagnostic)"
            throw ContainerizationError(
                .internalError,
                message: "command `launchctl \(args.joined(separator: " "))` failed with status \(status)\(diagnosticSuffix)"
            )
        }
    }

    /// Drain stdout before waiting so a child writing more than a pipe buffer cannot block.
    /// Foundation's run-loop wait adds polling latency to short launchctl queries.
    static func runReadingOutput(_ process: Foundation.Process) throws -> Data {
        let output = Pipe()
        process.standardOutput = output
        let completion = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in completion.signal() }
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        completion.wait()
        return data
    }

    private static func loadedPlistPath(fullServiceLabel: String) throws -> String? {
        let launchctl = Foundation.Process()
        launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        launchctl.arguments = ["print", fullServiceLabel]

        launchctl.standardError = FileHandle.nullDevice
        let outputData = try runReadingOutput(launchctl)
        guard launchctl.terminationStatus == 0,
            let outputText = String(data: outputData, encoding: .utf8)
        else {
            return nil
        }
        return plistPath(fromLaunchctlPrint: outputText)
    }

    private static func launchdLabel(inPlistAt plistPath: String) throws -> String {
        let data = try Data(contentsOf: URL(fileURLWithPath: plistPath))
        guard
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let label = plist["Label"] as? String,
            !label.isEmpty
        else {
            throw ContainerizationError(
                .invalidArgument,
                message: "launchd plist at \(plistPath) does not contain a Label"
            )
        }
        return label
    }

    private static func canonicalPath(_ path: String) -> String {
        path.withCString { pointer in
            guard let resolved = realpath(pointer, nil) else {
                return URL(fileURLWithPath: path).standardizedFileURL.path(percentEncoded: false)
            }
            defer { free(resolved) }
            return String(cString: resolved)
        }
    }

    /// Deregister a service by a launchd label.
    public static func deregister(fullServiceLabel label: String) throws {
        _ = try deregister(
            fullServiceLabel: label,
            timeoutSeconds: deregistrationTimeoutSeconds,
            runner: runLaunchctlCommand
        )
    }

    /// Deregister a service and pass return status
    public static func deregister(fullServiceLabel label: String, status: inout Int32) throws {
        status = try deregister(
            fullServiceLabel: label,
            timeoutSeconds: deregistrationTimeoutSeconds,
            runner: runLaunchctlCommand
        ).status
    }

    static func deregister(
        fullServiceLabel label: String,
        timeoutSeconds: TimeInterval,
        runner: LaunchctlCommandRunner
    ) throws -> LaunchctlCommandResult {
        let bootout = ["bootout", label]
        do {
            return try runner(bootout, timeoutSeconds)
        } catch is LaunchctlCommandTimeoutError {
            _ = try runner(["kill", "SIGKILL", label], timeoutSeconds)
            return try runner(bootout, timeoutSeconds)
        }
    }

    /// Restart a service by a launchd label.
    public static func kickstart(fullServiceLabel label: String) throws {
        _ = try runLaunchctlCommand(args: ["kickstart", "-k", label])
    }

    /// Send a signal to a service by a launchd label.
    public static func kill(fullServiceLabel label: String, signal: Int32 = 15) throws {
        _ = try runLaunchctlCommand(args: ["kill", "\(signal)", label])
    }

    /// Retrieve labels for all loaded launch units.
    public static func enumerate() throws -> [String] {
        let launchctl = Foundation.Process()
        launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        launchctl.arguments = ["list"]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        launchctl.standardOutput = stdoutPipe
        launchctl.standardError = stderrPipe

        try launchctl.run()
        let outputData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        launchctl.waitUntilExit()
        let status = launchctl.terminationStatus
        guard status == 0 else {
            throw ContainerizationError(
                .internalError, message: "command `launchctl list` failed with status \(status), message: \(String(data: stderrData, encoding: .utf8) ?? "no error message")")
        }

        guard let outputText = String(data: outputData, encoding: .utf8) else {
            throw ContainerizationError(
                .internalError, message: "could not decode output of command `launchctl list`, message: \(String(data: stderrData, encoding: .utf8) ?? "no error message")")
        }

        // The third field of each line of launchctl list output is the label
        return outputText.split { $0.isNewline }
            .map { String($0).split { $0.isWhitespace } }
            .filter { $0.count >= 3 }
            .map { String($0[2]) }
    }

    /// Check a service label in the current domain, or a qualified launchd target.
    public static func isRegistered(fullServiceLabel label: String) throws -> Bool {
        try isRegistered(fullServiceLabel: label, runner: runLaunchctlCommand)
    }

    static func isRegistered(
        fullServiceLabel label: String,
        runner: LaunchctlCommandRunner
    ) throws -> Bool {
        let components = label.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if components.count == 1, !label.isEmpty {
            // Existing callers also pass a bare label in the current domain.
            return try runner(["list", label], deregistrationTimeoutSeconds).status == 0
        }

        let missingDiagnostic: String
        if components.count == 2, components[0] == "system", !components[1].isEmpty {
            missingDiagnostic = "Could not find service \"\(components[1])\" in domain for system"
        } else if components.count == 3, UInt32(components[1]) != nil,
            !components[2].isEmpty, components[0] == "gui"
        {
            missingDiagnostic = "Could not find service \"\(components[2])\" in domain for user gui: \(components[1])"
        } else if components.count == 3, UInt32(components[1]) != nil,
            !components[2].isEmpty, components[0] == "user"
        {
            missingDiagnostic = "Could not find service \"\(components[2])\" in domain for uid: \(components[1])"
        } else {
            throw ContainerizationError(.invalidArgument, message: "invalid launchd service target \(label)")
        }

        let result = try runner(["print", label], deregistrationTimeoutSeconds)
        if result.status == 0 {
            return true
        }
        if result.status == 113,
            result.standardError.split(whereSeparator: \.isNewline).contains(where: { $0 == missingDiagnostic })
        {
            return false
        }
        throw ContainerizationError(
            .internalError,
            message: "could not confirm launchd service \(label) is inactive (status \(result.status))"
        )
    }

    private static func getLaunchdSessionType() throws -> String {
        let launchctl = Foundation.Process()
        launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        launchctl.arguments = ["managername"]

        launchctl.standardError = FileHandle.nullDevice
        let outputData = try runReadingOutput(launchctl)
        let status = launchctl.terminationStatus
        guard status == 0 else {
            throw ContainerizationError(.internalError, message: "command `launchctl managername` failed with status \(status)")
        }
        guard let outputText = String(data: outputData, encoding: .utf8) else {
            throw ContainerizationError(.internalError, message: "could not decode output of command `launchctl managername`")
        }
        return outputText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func getDomainString() throws -> String {
        let effectiveUserID = geteuid()
        if effectiveUserID == 0 {
            return LaunchPlist.Domain.System.rawValue.lowercased()
        }
        let currentSessionType = try getLaunchdSessionType()
        return try domainString(sessionType: currentSessionType, effectiveUserID: effectiveUserID)
    }

    static func domainString(sessionType: String, effectiveUserID: uid_t) throws -> String {
        if effectiveUserID == 0 {
            return LaunchPlist.Domain.System.rawValue.lowercased()
        }

        switch sessionType {
        case LaunchPlist.Domain.System.rawValue:
            return LaunchPlist.Domain.System.rawValue.lowercased()
        case LaunchPlist.Domain.Background.rawValue:
            return "user/\(effectiveUserID)"
        case LaunchPlist.Domain.Aqua.rawValue:
            return "gui/\(effectiveUserID)"
        default:
            throw ContainerizationError(.internalError, message: "unsupported session type \(sessionType)")
        }
    }
}
