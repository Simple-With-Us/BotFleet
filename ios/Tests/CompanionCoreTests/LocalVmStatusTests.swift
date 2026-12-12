import Foundation
import Testing
@testable import CompanionCore

@Suite("LocalVmStatus")
struct LocalVmStatusTests {
    @Test("Host comes from the BotFleet runtime, not the VM desktop")
    func runtimeHostLabels() {
        #expect(LocalVmStatus(platform: "darwin", ready: true).runtimeHostLabel == "Mac")
        #expect(LocalVmStatus(platform: "linux", ready: true).runtimeHostLabel == "Linux server")
        #expect(LocalVmStatus(platform: "win32").runtimeHostLabel == "Windows host")
        #expect(LocalVmStatus(ready: true).runtimeHostLabel == "Host not reported")
        #expect(LocalVmStatus(platform: "unexpected").runtimeHostLabel == "Host not reported")
        #expect(LocalVmStatus(ready: true).vmHealthLabel == "VM ready")
    }

    @Test("Decodes full payload including Mac SSH fields")
    func testDecodesFullPayload() throws {
        let json = """
        {
          "platform": "linux",
          "runtime": "docker",
          "available": ["docker"],
          "daemonUp": true,
          "daemonSlow": false,
          "image": true,
          "imageMatches": true,
          "managed": true,
          "container": "running",
          "network": "loopback",
          "security": "hardened",
          "persistence": "durable",
          "desktopReady": true,
          "ready": true,
          "problem": null,
          "image_ref": "localhost/botfleet/cua-local-vm:driver-0.20.0-v27",
          "base_image_ref": "trycua/cua-xfce:latest",
          "driver_version": "0.20.0",
          "container_name": "botfleet-computer-jay",
          "mode": "shared",
          "max_instances": 1,
          "idle_timeout_ms": 28800000,
          "allow_mac_ssh": true,
          "mac_ssh_alias": "mac"
        }
        """
        let status = try JSONDecoder().decode(LocalVmStatus.self, from: Data(json.utf8))
        #expect(status.ready == true)
        #expect(status.desktopReady == true)
        #expect(status.isRunning)
        #expect(!status.canStart)
        #expect(status.canStop)
        #expect(status.canRestart)
        #expect(status.canRemove)
        #expect(status.containerName == "botfleet-computer-jay")
        #expect(status.allowMacSsh == true)
        #expect(status.macSshAlias == "mac")
        #expect(status.statusSummary == "Ready")
    }

    @Test("Stopped container can start or restart")
    func testStoppedContainerControls() {
        let stopped = LocalVmStatus(
            runtime: "docker",
            daemonUp: true,
            image: true,
            container: "stopped",
            desktopReady: false,
            ready: false,
            problem: "Start the Local VM"
        )
        #expect(!stopped.isRunning)
        #expect(stopped.startActionName == "start")
        #expect(stopped.canStart)
        #expect(!stopped.canStop)
        #expect(stopped.canRestart)
        #expect(stopped.canRemove)
        #expect(stopped.statusSummary == "Start the Local VM")
    }

    @Test("Missing container offers run and partial older payloads still decode")
    func testMissingContainerAndPartialDecode() throws {
        let status = try JSONDecoder().decode(
            LocalVmStatus.self,
            from: Data(#"{"runtime":"docker","daemonUp":true,"image":true,"container":"missing"}"#.utf8)
        )
        #expect(status.startActionName == "run")
        #expect(status.canStart)
        #expect(!status.canRestart)
        #expect(!status.canRemove)
        #expect(status.allowMacSsh == nil)
        #expect(status.statusSummary == "Not created")
    }
}
