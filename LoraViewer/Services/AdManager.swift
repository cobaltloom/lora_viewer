import Foundation
import UIKit
import AppTrackingTransparency
import GoogleMobileAds
import UserNotifications

/// Banner ads on the screens other than the map, an app-open ad (see `appDidBecomeActive`), and a
/// rewarded ad that turns them off for `rewardDuration`. The subscription (`SubscriptionManager`)
/// turns them off for good. Every feature is free either way.
@MainActor
final class AdManager: ObservableObject {
    // Debug builds use Google's test ad units, so development never serves (or clicks) real ads.
    #if DEBUG
    static let bannerUnitID = "ca-app-pub-3940256099942544/2435281174"
    static let rewardedUnitID = "ca-app-pub-3940256099942544/1712485313"
    static let appOpenUnitID = "ca-app-pub-3940256099942544/5575463023"
    #else
    static let bannerUnitID = "ca-app-pub-6754188955033183/9583570803"
    static let rewardedUnitID = "ca-app-pub-6754188955033183/4079962683"
    /// Empty until the unit is created in AdMob; no app-open ad is requested while it is.
    static let appOpenUnitID = ""
    #endif
    static let rewardDuration: TimeInterval = 24 * 3600

    // The app-open ad is meant to be rare and never in the way while gliders are flying.
    // Debug builds shorten these two so the ad can be checked right away.
    #if DEBUG
    static let appOpenMinInterval: TimeInterval = 60
    static let appOpenGracePeriod: TimeInterval = 0
    #else
    /// At most one per this long.
    static let appOpenMinInterval: TimeInterval = 4 * 3600
    /// None in the first day after installing (or updating to the first version with it).
    static let appOpenGracePeriod: TimeInterval = 24 * 3600
    #endif
    /// Returning from the background counts as opening the app only after this long away.
    static let appOpenMinBackground: TimeInterval = 60
    /// Shown only if it is ready this soon after opening; later it would interrupt the map.
    static let appOpenShowWindow: TimeInterval = 4
    /// AdMob app-open ads expire after 4 h.
    static let appOpenAdMaxAge: TimeInterval = 4 * 3600
    /// None while an alert notification this recent is in Notification Center: gliders are flying.
    static let appOpenRecentAlertWindow: TimeInterval = 15 * 60

    /// From Firestore (`APISettings.appOpenAdsEnabled`); off until it says otherwise.
    var appOpenAdsEnabled = false
    var isSubscribed = false

    /// Ads are off until then, after watching a rewarded ad.
    @Published private(set) var rewardedAdFreeUntil: Date? {
        didSet { UserDefaults.standard.set(rewardedAdFreeUntil, forKey: Self.adFreeUntilKey) }
    }
    @Published private(set) var isStarted = false
    @Published private(set) var rewardedAd: RewardedAd?
    @Published private(set) var isLoadingRewardedAd = false

    private static let adFreeUntilKey = "rewardedAdFreeUntil"
    private static let firstLaunchKey = "appOpenAdFirstLaunch"
    private static let appOpenLastShownKey = "appOpenAdLastShown"
    private var startTask: Task<Void, Never>?

    private let firstLaunch: Date
    private var appOpenAd: AppOpenAd?
    private var appOpenAdLoadedAt: Date?
    private var isLoadingAppOpenAd = false
    private var isShowingAppOpenAd = false
    private let appOpenDelegate = AppOpenAdDelegate()
    /// Set when the app is opened: the ad may be shown until then.
    private var appOpenShowDeadline: Date?
    private var hasBecomeActive = false
    private var backgroundedAt: Date?

    init() {
        let defaults = UserDefaults.standard
        if let stored = defaults.object(forKey: Self.firstLaunchKey) as? Date {
            firstLaunch = stored
        } else {
            firstLaunch = Date()
            defaults.set(firstLaunch, forKey: Self.firstLaunchKey)
        }
        rewardedAdFreeUntil = defaults.object(forKey: Self.adFreeUntilKey) as? Date
        appOpenDelegate.onFinish = { [weak self] in
            self?.isShowingAppOpenAd = false
        }
    }

    var isRewardActive: Bool {
        guard let rewardedAdFreeUntil else { return false }
        return Date() < rewardedAdFreeUntil
    }

    /// Asks for tracking permission (personalized ads; ads are shown either way), then starts the
    /// SDK. Call once the app is active: the permission prompt doesn't show otherwise.
    func start() {
        guard startTask == nil else { return }
        startTask = Task {
            if ATTrackingManager.trackingAuthorizationStatus == .notDetermined {
                _ = await ATTrackingManager.requestTrackingAuthorization()
            }
            _ = await MobileAds.shared.start()
            isStarted = true
            await showAppOpenAdIfDue()
            await loadRewardedAd()
        }
    }

    func appDidEnterBackground() {
        backgroundedAt = Date()
    }

    /// Launching, or coming back after `appOpenMinBackground` away, counts as opening the app; other
    /// activations (the tracking prompt, Control Center, a quick app switch) don't.
    func appDidBecomeActive() {
        let isOpening: Bool
        if !hasBecomeActive {
            hasBecomeActive = true
            isOpening = true
        } else if let backgroundedAt {
            isOpening = Date().timeIntervalSince(backgroundedAt) >= Self.appOpenMinBackground
        } else {
            isOpening = false
        }
        backgroundedAt = nil
        guard isOpening else { return }
        appOpenShowDeadline = Date().addingTimeInterval(Self.appOpenShowWindow)
        // Before the SDK has started, `start` calls this once it has.
        if isStarted { Task { await showAppOpenAdIfDue() } }
    }

    private var isAppOpenAdAllowed: Bool {
        let now = Date()
        guard appOpenAdsEnabled, !Self.appOpenUnitID.isEmpty, !isSubscribed, !isRewardActive,
              !isShowingAppOpenAd,
              now.timeIntervalSince(firstLaunch) >= Self.appOpenGracePeriod else { return false }
        if let last = UserDefaults.standard.object(forKey: Self.appOpenLastShownKey) as? Date,
           now.timeIntervalSince(last) < Self.appOpenMinInterval {
            return false
        }
        return true
    }

    private var isWithinShowWindow: Bool {
        appOpenShowDeadline.map { Date() < $0 } ?? false
    }

    /// Shows the app-open ad if the app was just opened and nothing rules it out, loading it first
    /// if needed; one that only arrives after `appOpenShowWindow` is kept for the next opening.
    private func showAppOpenAdIfDue() async {
        guard isWithinShowWindow, isAppOpenAdAllowed, !(await hasRecentAlert()) else { return }
        if let loadedAt = appOpenAdLoadedAt, Date().timeIntervalSince(loadedAt) >= Self.appOpenAdMaxAge {
            appOpenAd = nil
            appOpenAdLoadedAt = nil
        }
        if appOpenAd == nil {
            guard !isLoadingAppOpenAd else { return }
            isLoadingAppOpenAd = true
            appOpenAd = try? await AppOpenAd.load(with: Self.appOpenUnitID, request: Request())
            appOpenAdLoadedAt = appOpenAd == nil ? nil : Date()
            isLoadingAppOpenAd = false
        }
        guard let ad = appOpenAd, isWithinShowWindow, isAppOpenAdAllowed,
              let root = Self.topViewController() else { return }
        appOpenAd = nil
        appOpenAdLoadedAt = nil
        appOpenShowDeadline = nil
        isShowingAppOpenAd = true
        UserDefaults.standard.set(Date(), forKey: Self.appOpenLastShownKey)
        ad.fullScreenContentDelegate = appOpenDelegate
        ad.present(from: root)
    }

    /// Whether an altitude/proximity alert was posted within `appOpenRecentAlertWindow` and is
    /// still in Notification Center.
    private func hasRecentAlert() async -> Bool {
        let cutoff = Date().addingTimeInterval(-Self.appOpenRecentAlertWindow)
        return await UNUserNotificationCenter.current().deliveredNotifications().contains { $0.date >= cutoff }
    }

    func loadRewardedAd() async {
        guard rewardedAd == nil, !isLoadingRewardedAd else { return }
        isLoadingRewardedAd = true
        defer { isLoadingRewardedAd = false }
        rewardedAd = try? await RewardedAd.load(with: Self.rewardedUnitID, request: Request())
    }

    /// Shows the loaded rewarded ad; watching it to the end turns ads off for `rewardDuration`.
    func showRewardedAd() {
        guard let ad = rewardedAd, let root = Self.topViewController() else { return }
        rewardedAd = nil
        ad.present(from: root) { [weak self] in
            Task { @MainActor in
                self?.grantReward()
            }
        }
        Task { await loadRewardedAd() }
    }

    private func grantReward() {
        rewardedAdFreeUntil = Date().addingTimeInterval(Self.rewardDuration)
        // Re-evaluate isRewardActive when the reward runs out.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.rewardDuration + 1))
            self?.objectWillChange.send()
        }
    }

    static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.keyWindow?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

/// Clears `AdManager`'s showing flag once the app-open ad is gone.
private final class AppOpenAdDelegate: NSObject, FullScreenContentDelegate {
    var onFinish: (@MainActor () -> Void)?

    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        Task { @MainActor in onFinish?() }
    }

    func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        Task { @MainActor in onFinish?() }
    }
}
