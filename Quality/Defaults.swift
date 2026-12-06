//
//  Defaults.swift
//  Quality
//
//  Created by Vincent Neo on 23/4/22.
//

import Foundation

class Defaults: ObservableObject {
    static let shared = Defaults()
    private let kUserPreferIconStatusBarItem = "com.biking.RateSync-Key-UserPreferIconStatusBarItem"
    private let kSelectedDeviceUID = "com.biking.RateSync-Key-SelectedDeviceUID"
    private let kUserPreferBitDepthDetection = "com.biking.RateSync-Key-BitDepthDetection"
    private let kShellScriptPath = "KeyShellScriptPath"
    private let kUserPreferSampleRateMultiples = "PreferSampleRateMultiples"
    private let kAutoEQEnabled = "com.biking.RateSync-Key-AutoEQEnabled"
    private let kPauseBeforeSampleRateSwitch = "PauseBeforeSampleRateSwitch"
    private let kDACSettleDelay = "DACSettleDelay"
    private let kEnableProcessTapConflictProbe = "KeyEnableProcessTapConflictProbe"
    static let dacSettleDelays: [TimeInterval] = [0.3, 0.5, 0.8, 1.0]
    
    private init() {
        UserDefaults.standard.register(defaults: [
            kUserPreferIconStatusBarItem : true,
            kUserPreferBitDepthDetection : false,
            kUserPreferSampleRateMultiples : false,
            kAutoEQEnabled : false,
            kPauseBeforeSampleRateSwitch : false,
            kDACSettleDelay : 0.5,
            kEnableProcessTapConflictProbe : false
        ])

        if let path = UserDefaults.standard.string(forKey: kShellScriptPath),
           !Self.isValidScriptPathAtLaunch(path) {
            UserDefaults.standard.removeObject(forKey: kShellScriptPath)
            self.shellScriptPath = nil
        } else {
            self.shellScriptPath = UserDefaults.standard.string(forKey: kShellScriptPath)
        }
        self.userPreferIconStatusBarItem = UserDefaults.standard.bool(forKey: kUserPreferIconStatusBarItem)
        self.userPreferBitDepthDetection = UserDefaults.standard.bool(forKey: kUserPreferBitDepthDetection)
        self.userPreferSampleRateMultiples = UserDefaults.standard.bool(forKey: kUserPreferSampleRateMultiples)
        // Clear deprecated source monitoring and priority settings so old values no longer persist.
        for deprecatedKey in [
            "com.biking.RateSync-Key-MonitoredBundleIdentifier",
            "com.biking.RateSync-Key-PlayerPriorityBundleIdentifiers",
            "com.biking.RateSync-Key-TemporarySourceLockBundleIdentifier",
            "com.biking.RateSync-Key-TemporarySourceLockExpiresAt"
        ] {
            UserDefaults.standard.removeObject(forKey: deprecatedKey)
        }
        self.autoEQEnabled = UserDefaults.standard.bool(forKey: kAutoEQEnabled)
        self.pauseBeforeSampleRateSwitch = UserDefaults.standard.bool(forKey: kPauseBeforeSampleRateSwitch)
        let delay = UserDefaults.standard.double(forKey: kDACSettleDelay)
        self.dacSettleDelay = Self.dacSettleDelays.contains(delay) ? delay : 0.5
        self.enableProcessTapConflictProbe = UserDefaults.standard.bool(forKey: kEnableProcessTapConflictProbe)
        self.updateChannel = UpdateChannelPolicy.resolvedChannel()
    }

    @Published var updateChannel: UpdateChannel {
        willSet {
            UserDefaults.standard.set(newValue.rawValue, forKey: UpdateChannelPolicy.userDefaultsKey)
        }
    }

    @Published var pauseBeforeSampleRateSwitch: Bool {
        didSet { UserDefaults.standard.set(pauseBeforeSampleRateSwitch, forKey: kPauseBeforeSampleRateSwitch) }
    }

    @Published var dacSettleDelay: TimeInterval {
        didSet { UserDefaults.standard.set(dacSettleDelay, forKey: kDACSettleDelay) }
    }
    
    @Published var userPreferSampleRateMultiples: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: kUserPreferSampleRateMultiples)
        }
    }
    
    @Published var userPreferIconStatusBarItem: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: kUserPreferIconStatusBarItem)
        }
    }
    
    var selectedDeviceUID: String? {
        get {
            return UserDefaults.standard.string(forKey: kSelectedDeviceUID)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: kSelectedDeviceUID)
        }
    }
    
    @Published var shellScriptPath: String? {
        willSet {
            UserDefaults.standard.setValue(newValue, forKey: kShellScriptPath)
        }
    }
    
    @Published var userPreferBitDepthDetection: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: kUserPreferBitDepthDetection)
        }
    }

    /// Auto-switch Apple Music's built-in EQ preset to match the genre of
    /// the currently playing track (Apple Music only; needs Accessibility
    /// permission for UI automation).
    @Published var autoEQEnabled: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: kAutoEQEnabled)
        }
    }

    @Published var enableProcessTapConflictProbe: Bool {
        willSet {
            UserDefaults.standard.set(newValue, forKey: kEnableProcessTapConflictProbe)
        }
    }

    var statusBarItemTitle: String {
        let title = self.userPreferIconStatusBarItem ? NSLocalizedString("Show Sample Rate", comment: "Status bar item toggle") : NSLocalizedString("Show Icon", comment: "Status bar item toggle")
        return title
    }

    static func isValidScriptPathAtLaunch(_ path: String) -> Bool {
        UserScriptValidator.isValid(at: path)
    }
}
