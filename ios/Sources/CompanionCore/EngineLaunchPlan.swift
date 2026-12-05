import Foundation

/// The program a native turn launches: the executable, the arguments it is
/// given, the environment the launch adds to the turn's own, and the session
/// posture the launch needs.
///
/// A matrix row names one executable per engine.  Some engines answer under
/// more than one program (Muse Code ships its own ACP server beside the
/// community adapter), so the runner asks a resolver for the plan instead of
/// reading the row, and the plan carries the config options the session must
/// be put into before the prompt is sent.
public struct EngineLaunchPlan: Equatable, Sendable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    /// Session config options the launch needs, applied before the prompt.
    public let sessionConfigOptions: [String: String]

    public init(
        executable: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        sessionConfigOptions: [String: String] = [:]
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.sessionConfigOptions = sessionConfigOptions
    }
}

/// Resolves the program a turn launches, given the environment the turn runs in.
public protocol EngineLaunchPlanResolving: Sendable {
    /// The plan for `engineId`, or nil to use the matrix row's own executable.
    func launchPlan(engineId: String, environment: [String: String]) async -> EngineLaunchPlan?
}
