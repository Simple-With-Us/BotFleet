import Foundation

/// Where the Mac menu bar's File and Help items lead (BF-2729).
public enum MacMenuDestinations {
    /// The repository, whose README and `docs` folder are the documentation
    /// today; the same place the Electron app's Help item opened.
    public static let documentation = URL(string: "https://github.com/Simple-With-Us/BotFleet")!
}
