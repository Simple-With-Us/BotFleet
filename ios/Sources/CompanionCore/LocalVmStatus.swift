import Foundation

/// Live Local VM state reported by `GET /api/local-computer` and
/// `POST /api/local-computer/:action`.  All fields decode defensively so older
/// or partial server responses never fail decoding.
public struct LocalVmStatus: Codable, Equatable, Sendable {
    public let platform: String?
    public let runtime: String?
    public let available: [String]?
    public let daemonUp: Bool?
    public let daemonSlow: Bool?
    public let image: Bool?
    public let imageMatches: Bool?
    public let managed: Bool?
    public let container: String?
    public let network: String?
    public let security: String?
    public let persistence: String?
    public let desktopReady: Bool?
    public let ready: Bool?
    public let problem: String?
    public let imageRef: String?
    public let baseImageRef: String?
    public let driverVersion: String?
    public let containerName: String?
    public let mode: String?
    public let maxInstances: Int?
    public let idleTimeoutMs: Int?
    public let allowMacSsh: Bool?
    public let macSshAlias: String?

    enum CodingKeys: String, CodingKey {
        case platform, runtime, available, daemonUp, daemonSlow, image, imageMatches, managed
        case container, network, security, persistence, desktopReady, ready, problem
        case imageRef = "image_ref"
        case baseImageRef = "base_image_ref"
        case driverVersion = "driver_version"
        case containerName = "container_name"
        case mode
        case maxInstances = "max_instances"
        case idleTimeoutMs = "idle_timeout_ms"
        case allowMacSsh = "allow_mac_ssh"
        case macSshAlias = "mac_ssh_alias"
    }

    public init(
        platform: String? = nil,
        runtime: String? = nil,
        available: [String]? = nil,
        daemonUp: Bool? = nil,
        daemonSlow: Bool? = nil,
        image: Bool? = nil,
        imageMatches: Bool? = nil,
        managed: Bool? = nil,
        container: String? = nil,
        network: String? = nil,
        security: String? = nil,
        persistence: String? = nil,
        desktopReady: Bool? = nil,
        ready: Bool? = nil,
        problem: String? = nil,
        imageRef: String? = nil,
        baseImageRef: String? = nil,
        driverVersion: String? = nil,
        containerName: String? = nil,
        mode: String? = nil,
        maxInstances: Int? = nil,
        idleTimeoutMs: Int? = nil,
        allowMacSsh: Bool? = nil,
        macSshAlias: String? = nil
    ) {
        self.platform = platform
        self.runtime = runtime
        self.available = available
        self.daemonUp = daemonUp
        self.daemonSlow = daemonSlow
        self.image = image
        self.imageMatches = imageMatches
        self.managed = managed
        self.container = container
        self.network = network
        self.security = security
        self.persistence = persistence
        self.desktopReady = desktopReady
        self.ready = ready
        self.problem = problem
        self.imageRef = imageRef
        self.baseImageRef = baseImageRef
        self.driverVersion = driverVersion
        self.containerName = containerName
        self.mode = mode
        self.maxInstances = maxInstances
        self.idleTimeoutMs = idleTimeoutMs
        self.allowMacSsh = allowMacSsh
        self.macSshAlias = macSshAlias
    }

    /// The API reports the host running BotFleet, not the Linux guest or the device displaying this page.
    public var runtimeHostLabel: String {
        switch platform?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "darwin": return "Mac"
        case "linux": return "Linux server"
        case "win32": return "Windows host"
        default: return "Host not reported"
        }
    }

    /// VM infrastructure/desktop health does not test whether bot engines are installed in the guest.
    public var vmHealthLabel: String { ready == true ? "VM ready" : statusSummary }

    public var isRunning: Bool { container == "running" }

    /// The lifecycle action (`start` or `run`) to bring up the VM when it is not running.
    public var startActionName: String? {
        guard daemonUp == true, image == true else { return nil }
        switch container {
        case "created", "stopped":
            return "start"
        case "missing":
            return "run"
        default:
            return nil
        }
    }

    public var canStart: Bool { startActionName != nil }
    public var canStop: Bool { container == "running" }
    public var canRestart: Bool { daemonUp == true && image == true && container != nil && container != "missing" }
    public var canRemove: Bool { container != nil && container != "missing" }

    public var statusSummary: String {
        if ready == true {
            return "Ready"
        }
        if let problem, !problem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return problem
        }
        if container == "running" && desktopReady == false {
            return "Desktop starting"
        }
        if let container {
            switch container {
            case "running": return "Running"
            case "stopped": return "Stopped"
            case "created": return "Created"
            case "missing": return "Not created"
            default: return container.capitalized
            }
        }
        if daemonSlow == true {
            return "Waiting for runtime"
        }
        if daemonUp == false {
            return "Runtime stopped"
        }
        return "Unknown"
    }
}

/// Live Remote / Cloud VM (VPS) state reported by `GET /api/vps-computer` and
/// `POST /api/vps-computer/:action`.  All fields decode defensively so older or
/// partial server responses never fail decoding, and `sshAlias` stays optional
/// because companion-proxied responses scrub it.
public struct RemoteVmStatus: Codable, Equatable, Sendable {
    public let configured: Bool?
    public let sshAlias: String?
    public let daemonUp: Bool?
    public let image: Bool?
    public let imageMatches: Bool?
    public let managed: Bool?
    public let container: String?
    public let network: String?
    public let mounts: String?
    public let security: String?
    public let desktopReady: Bool?
    public let desktopError: String?
    public let desktopUnreachable: Bool?
    public let ready: Bool?
    public let problem: String?
    public let imageRef: String?
    public let baseImageRef: String?
    public let driverVersion: String?
    public let containerName: String?
    public let imageOutdated: Bool?

    enum CodingKeys: String, CodingKey {
        case configured, sshAlias, daemonUp, image, imageMatches, managed
        case container, network, mounts, security, desktopReady, desktopUnreachable
        case ready, problem, imageOutdated
        case desktopError = "desktop_error"
        case imageRef = "image_ref"
        case baseImageRef = "base_image_ref"
        case driverVersion = "driver_version"
        case containerName = "container_name"
    }

    public init(
        configured: Bool? = nil,
        sshAlias: String? = nil,
        daemonUp: Bool? = nil,
        image: Bool? = nil,
        imageMatches: Bool? = nil,
        managed: Bool? = nil,
        container: String? = nil,
        network: String? = nil,
        mounts: String? = nil,
        security: String? = nil,
        desktopReady: Bool? = nil,
        desktopError: String? = nil,
        desktopUnreachable: Bool? = nil,
        ready: Bool? = nil,
        problem: String? = nil,
        imageRef: String? = nil,
        baseImageRef: String? = nil,
        driverVersion: String? = nil,
        containerName: String? = nil,
        imageOutdated: Bool? = nil
    ) {
        self.configured = configured
        self.sshAlias = sshAlias
        self.daemonUp = daemonUp
        self.image = image
        self.imageMatches = imageMatches
        self.managed = managed
        self.container = container
        self.network = network
        self.mounts = mounts
        self.security = security
        self.desktopReady = desktopReady
        self.desktopError = desktopError
        self.desktopUnreachable = desktopUnreachable
        self.ready = ready
        self.problem = problem
        self.imageRef = imageRef
        self.baseImageRef = baseImageRef
        self.driverVersion = driverVersion
        self.containerName = containerName
        self.imageOutdated = imageOutdated
    }

    public var isRunning: Bool { container == "running" }

    /// The lifecycle action (`start` or `provision`) to bring up the Remote VM when it is not running.
    public var startActionName: String? {
        guard configured == true, daemonUp == true else { return nil }
        switch container {
        case "stopped":
            return "start"
        case "missing":
            return "provision"
        default:
            return nil
        }
    }

    public var canStart: Bool { startActionName != nil }
    public var canStop: Bool { container == "running" }
    public var canRestart: Bool { configured == true && daemonUp == true && container != nil && container != "missing" }
    public var canRemove: Bool { configured == true && container != nil && container != "missing" }

    public var statusSummary: String {
        if configured == false {
            return "Not configured"
        }
        if ready == true {
            return "Ready"
        }
        if let problem, !problem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return problem
        }
        if container == "running" && desktopReady == false {
            return "Desktop starting"
        }
        if let container {
            switch container {
            case "running": return "Running"
            case "stopped": return "Stopped"
            case "missing": return "Not created"
            default: return container.capitalized
            }
        }
        if daemonUp == false {
            return "Host unreachable"
        }
        return "Unknown"
    }
}
