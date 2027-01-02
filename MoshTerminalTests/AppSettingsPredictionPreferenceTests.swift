import Prediction
import XCTest
@testable import MoshTerminal

final class AppSettingsPredictionPreferenceTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suiteName = "AppSettingsPredictionPreferenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    func testDefaultPredictionPreferenceIsAlways() {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.predictionDisplayPreference, .always)
    }

    func testStoredAdaptiveClampsToAlwaysInShipping() {
        XCTAssertEqual(AppSettings.shippingPreference(for: .adaptive), .always)
        XCTAssertEqual(AppSettings.shippingPreference(for: .experimental), .always)
        XCTAssertEqual(AppSettings.shippingPreference(for: .off), .off)
    }
}
