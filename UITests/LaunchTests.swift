import XCTest

/// Launch metric gate (issue #9): cold launch to the first
/// `XCTApplicationLaunchMetric` sample, budgeted at < 400 ms cold /
/// < 150 ms warm (see `StartupBudget` in `Sources/Kestrel/Perf/`).
///
/// STATUS: deliberately NOT wired into `project.yml` yet. Tonight's
/// parallel-agent rule is "no XCUITests or UI test targets" (unit
/// tests + simulator build only, so agents do not serialize on the
/// Simulator). To enable: add a `KestrelUITests` target
/// (`bundle.unit-test` → `bundle.ui-testing`, sources `UITests/`,
/// dependency on `Kestrel`) and add it to the scheme's test action,
/// then run this file twice — the first run records the performance
/// baseline (Test Navigator → right-click the test → the baseline
/// is stored with the test plan results; commit the generated
/// baseline alongside the test plan), later runs fail on regression
/// beyond the test plan's baseline tolerance. The in-app numbers
/// behind the same budget are signposted by `LaunchProfiler`
/// (Launch/CoreInit/FirstFrame/SessionRestore intervals) and
/// recorded in `LaunchBaseline` (UserDefaults
/// `kestrel.launchBaseline.v1`) on every launch.
final class LaunchTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// Cold launch: app not running, launch via the metric.
    func testColdLaunchToFirstFrame() {
        let app = XCUIApplication()
        app.launchArguments.append("--UITests")
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            app.launch()
        }
    }

    /// Warm launch: terminate, then relaunch — dyld/framework
    /// caches are resident, so this must land under 150 ms.
    /// Passes `--kestrel-warm-launch` so the in-app baseline files
    /// the sample under the warm kind (see `KestrelApp.init`).
    func testWarmLaunchToFirstFrame() {
        let app = XCUIApplication()
        app.launchArguments.append("--UITests")
        app.launchArguments.append("--kestrel-warm-launch")
        app.launch()
        app.terminate()
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            app.launch()
        }
    }
}
