import SwiftUI

/// Personal-fork addition (docs/PERSONAL_FORK.md). A TestFlight build is updated by TestFlight, so the
/// GitHub release check must not offer an upstream download over it: that `.ipa` carries a different
/// bundle id and would install beside this one, with an empty database.
///
/// `NOOP_TESTFLIGHT` is set only by `.github/fork/configure.sh testflight`, which the TestFlight
/// workflow runs. Development, sideload and macOS builds compile without it and keep upstream behaviour.
enum TestFlightDistribution {
    #if NOOP_TESTFLIGHT
    static let isActive = true
    #else
    static let isActive = false
    #endif
}

extension View {
    /// Removes the view from TestFlight builds; a no-op everywhere else.
    @ViewBuilder
    func hiddenOnTestFlight() -> some View {
        if TestFlightDistribution.isActive {
            EmptyView()
        } else {
            self
        }
    }
}
