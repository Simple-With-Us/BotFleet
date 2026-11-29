import Foundation

/// Where the Mac menu bar's File and Help items lead (BF-2729).
public enum MacMenuDestinations {
    /// The product's site, which carries the documentation.
    public static let documentation = URL(string: "https://botfleet.app")!
}
