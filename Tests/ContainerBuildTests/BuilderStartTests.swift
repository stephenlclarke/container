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

import ContainerResource
import Testing

@testable import ContainerBuild

struct BuilderStartTests {
    @Test(arguments: [false, true])
    func startOptionsPreserveExplicitDNSAndSSHSettings(debug: Bool) throws {
        let ssh = try BuildSSHForwarding.resolve(values: ["default=/tmp/agent"], environment: [:], isSocket: { _ in true })
        let options = Builder.StartOptions(
            cpus: 2, memory: "1g",
            dns: .init(domain: "lab.local", nameservers: ["10.0.0.1"], options: ["ndots:2"], searchDomains: ["lab.local"]),
            ssh: ssh, id: "buildkit", containerSystemConfig: .init(), debug: debug)
        #expect(options.dns.domain == "lab.local")
        #expect(options.dns.nameservers == ["10.0.0.1"])
        #expect(options.dns.searchDomains == ["lab.local"])
        #expect(options.dns.options == ["ndots:2"])
        #expect(options.ssh?.socketMounts.first?.hostPath == "/tmp/agent")
        let image = ImageDescription(
            reference: "docker.io/library/alpine:latest",
            descriptor: .init(mediaType: "application/vnd.oci.image.manifest.v1+json", digest: "sha256:" + String(repeating: "0", count: 64), size: 0))
        let config = options.configuration(
            image: image, environment: ["NO_COLOR=true"], exportsMount: "/tmp/exports", resources: try options.resources(), network: "default")
        #expect(config.initProcess.executable == "/usr/local/bin/container-builder-shim")
        #expect(Builder.debugEnabled(inShimArguments: config.initProcess.arguments) == debug)
        #expect(config.initProcess.environment == ["NO_COLOR=true"])
        #expect(config.resources.cpus == 2)
        #expect(config.dns?.domain == "lab.local")
        #expect(config.labels[BuildSSHForwarding.builderSocketLabel] == ssh.builderSocketLabelValue)
        #expect(!config.ssh)
        let socket = try #require(ssh.socketMounts.first)
        #expect(config.mounts.map(\.destination) == ["/run", "/var/lib/container-builder-shim/exports", socket.guestPath])
        #expect(config.mounts.last?.source == "/tmp/agent")
    }

    @Test func invalidBuilderIDFailsBeforeContactingDaemon() async {
        let options = Builder.StartOptions(
            cpus: nil, memory: nil, dns: .init(domain: nil, nameservers: [], options: [], searchDomains: []), id: "bad/id", containerSystemConfig: .init())
        await #expect(throws: (any Error).self) {
            try await Builder.start(
                options: options, log: .init(label: "test"),
                progressUpdate: { _ in
                    Issue.record("Reported progress for an invalid builder ID")
                })
        }
    }

    @Test
    func dnsConfigurationChangedTreatsMissingAndEmptyAsEquivalent() {
        let desired = ContainerConfiguration.DNSConfiguration()

        #expect(!Builder.dnsConfigurationChanged(existing: nil, desired: desired))
    }

    @Test
    func dnsConfigurationChangedDetectsRemovedConfiguration() {
        let existing = ContainerConfiguration.DNSConfiguration(
            nameservers: ["1.1.1.1"],
            domain: "corp.local",
            searchDomains: ["corp.local"],
            options: ["ndots:2"]
        )
        let desired = ContainerConfiguration.DNSConfiguration()

        #expect(Builder.dnsConfigurationChanged(existing: existing, desired: desired))
    }

    @Test
    func dnsConfigurationChangedDetectsAddedConfiguration() {
        let desired = ContainerConfiguration.DNSConfiguration(
            nameservers: ["8.8.8.8"],
            domain: "lab.local",
            searchDomains: ["lab.local"],
            options: ["timeout:1"]
        )

        #expect(Builder.dnsConfigurationChanged(existing: nil, desired: desired))
    }

    // MARK: - Shim arguments

    @Test
    func shimArgumentsLeaveDebugOffByDefault() {
        #expect(Builder.shimArguments(debug: false, useRosetta: true) == ["--vsock", "--dns-nameserver", "127.0.0.1"])
    }

    @Test
    func shimArgumentsAddDebugWhenAsked() {
        #expect(Builder.shimArguments(debug: true, useRosetta: true) == ["--debug", "--vsock", "--dns-nameserver", "127.0.0.1"])
    }

    @Test(arguments: [true, false])
    func shimArgumentsUseQemuOnlyWithoutRosetta(debug: Bool) {
        let arguments = Builder.shimArguments(debug: debug, useRosetta: false)

        #expect(arguments.contains("--enable-qemu"))
        #expect(arguments.contains("--vsock"))
        #expect(arguments.contains("--debug") == debug)
        #expect(!Builder.shimArguments(debug: debug, useRosetta: true).contains("--enable-qemu"))
    }

    @Test(arguments: [true, false], [true, false])
    func debugEnabledReadsBackWhatShimArgumentsSet(debug: Bool, useRosetta: Bool) {
        let arguments = Builder.shimArguments(debug: debug, useRosetta: useRosetta)

        #expect(Builder.debugEnabled(inShimArguments: arguments) == debug)
    }

    @Test
    func debugEnabledRecognizesBuildersStartedByEarlierVersions() {
        // Earlier versions always started the shim with `--debug`.
        #expect(Builder.debugEnabled(inShimArguments: ["--debug", "--vsock"]))
        #expect(Builder.debugEnabled(inShimArguments: ["--debug", "--vsock", "--enable-qemu"]))
        #expect(!Builder.debugEnabled(inShimArguments: []))
    }
}
