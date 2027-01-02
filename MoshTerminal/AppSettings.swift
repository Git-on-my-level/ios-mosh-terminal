import Prediction
import SwiftUI

final class AppSettings: ObservableObject {
    enum ThemeMode: String, CaseIterable, Identifiable {
        case system
        case light
        case dark

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .system:
                return "System"
            case .light:
                return "Light"
            case .dark:
                return "Dark"
            }
        }

        var preferredColorScheme: ColorScheme? {
            switch self {
            case .system:
                return nil
            case .light:
                return .light
            case .dark:
                return .dark
            }
        }
    }

    private enum Keys {
        static let fontSize = "settings.fontSize"
        static let themeMode = "settings.themeMode"
        static let keepAwake = "settings.keepAwake"
        static let predictionDisplayPreference = "settings.predictionDisplayPreference"
        static let terminalThemeId = "settings.terminalThemeId"
#if DEBUG
    static let debugOverlayEnabled = "settings.debugOverlayEnabled"
    static let debugLoggingEnabled = "settings.debugLoggingEnabled"
    static let debugPredictionEnabled = "settings.debugPredictionEnabled"
#endif
    }

    private let defaults: UserDefaults

    @Published var fontSize: Double {
        didSet {
            defaults.set(fontSize, forKey: Keys.fontSize)
        }
    }

    @Published var themeMode: ThemeMode {
        didSet {
            defaults.set(themeMode.rawValue, forKey: Keys.themeMode)
        }
    }

    @Published var keepAwake: Bool {
        didSet {
            defaults.set(keepAwake, forKey: Keys.keepAwake)
        }
    }

    @Published var predictionDisplayPreference: PredictionDisplayPreference {
        didSet {
            defaults.set(predictionDisplayPreference.rawValue, forKey: Keys.predictionDisplayPreference)
        }
    }

    @Published var terminalThemeId: String {
        didSet {
            defaults.set(terminalThemeId, forKey: Keys.terminalThemeId)
        }
    }

#if DEBUG
    @Published var debugOverlayEnabled: Bool {
        didSet {
            defaults.set(debugOverlayEnabled, forKey: Keys.debugOverlayEnabled)
        }
    }
    
    @Published var debugLoggingEnabled: Bool {
        didSet {
            defaults.set(debugLoggingEnabled, forKey: Keys.debugLoggingEnabled)
            DebugLogger.shared.isEnabled = debugLoggingEnabled
        }
    }

    @Published var debugPredictionEnabled: Bool {
        didSet {
            defaults.set(debugPredictionEnabled, forKey: Keys.debugPredictionEnabled)
        }
    }

#endif

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedFontSize = defaults.object(forKey: Keys.fontSize) as? Double ?? 14
        fontSize = storedFontSize.clamped(to: 10...24)
        if let storedTheme = defaults.string(forKey: Keys.themeMode),
           let themeMode = ThemeMode(rawValue: storedTheme) {
            self.themeMode = themeMode
        } else {
            themeMode = .dark
        }
        keepAwake = defaults.object(forKey: Keys.keepAwake) as? Bool ?? false
        if let storedPreference = defaults.string(forKey: Keys.predictionDisplayPreference),
           let preference = PredictionDisplayPreference(rawValue: storedPreference) {
#if DEBUG
            predictionDisplayPreference = preference
#else
            predictionDisplayPreference = Self.shippingPreference(for: preference)
#endif
        } else {
            predictionDisplayPreference = .always
        }
        terminalThemeId = defaults.string(forKey: Keys.terminalThemeId) ?? "default"

#if DEBUG
        debugOverlayEnabled = defaults.object(forKey: Keys.debugOverlayEnabled) as? Bool ?? false
        debugLoggingEnabled = defaults.object(forKey: Keys.debugLoggingEnabled) as? Bool ?? false
        debugPredictionEnabled = defaults.object(forKey: Keys.debugPredictionEnabled) as? Bool ?? false
        DebugLogger.shared.isEnabled = debugLoggingEnabled
#endif
    }

    /// Release builds only offer predictions on or off.
    static func shippingPreference(for stored: PredictionDisplayPreference) -> PredictionDisplayPreference {
        stored == .off ? .off : .always
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
