import SwiftUI
import SwiftData

extension EnvironmentValues {
    /// Whether to show metric units (km, cm, kg). Set once at each app's root
    /// from the user's profile setting; views read it with
    /// `@Environment(\.usesMetric)`.
    @Entry public var usesMetric: Bool = UnitsPreference.system.usesMetric()
}

/// Reads the profile's units setting and passes it down as `\.usesMetric`.
/// Uses a query so a change in Profile (or from another device) applies
/// immediately everywhere.
public struct UnitsFromProfile: ViewModifier {
    @Query private var profiles: [UserProfile]

    public init() {}

    private var usesMetric: Bool {
        let profile = profiles.min { ($0.createdAt ?? .distantFuture) < ($1.createdAt ?? .distantFuture) }
        return (profile?.unitsPreference ?? .system).usesMetric()
    }

    public func body(content: Content) -> some View {
        content.environment(\.usesMetric, usesMetric)
    }
}

extension View {
    /// Apply the profile's units setting to this view hierarchy
    public func unitsFromProfile() -> some View {
        modifier(UnitsFromProfile())
    }
}
