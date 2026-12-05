package com.cobaltloom.loraviewer.data.ads

import android.app.Activity
import android.app.NotificationManager
import android.content.Context
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.longPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.cobaltloom.loraviewer.BuildConfig
import com.google.android.gms.ads.AdError
import com.google.android.gms.ads.AdRequest
import com.google.android.gms.ads.FullScreenContentCallback
import com.google.android.gms.ads.LoadAdError
import com.google.android.gms.ads.MobileAds
import com.google.android.gms.ads.appopen.AppOpenAd
import com.google.android.gms.ads.rewarded.RewardedAd
import com.google.android.gms.ads.rewarded.RewardedAdLoadCallback
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

private val Context.adsDataStore by preferencesDataStore(name = "ads")

/** The [AdManager] for the screens that show ads; null in previews. */
val LocalAdManager = staticCompositionLocalOf<AdManager?> { null }

/**
 * Banner ads on the screens other than the map, an app-open ad (see [onActivityStart]), and a
 * rewarded ad that turns them off for [REWARD_DURATION_MILLIS]. Every feature is free either way.
 * One per process ([get]), so recreating the activity doesn't look like opening the app.
 */
class AdManager private constructor(context: Context) {
    data class State(
        val isStarted: Boolean = false,
        /** Ads are off until then (epoch millis), after watching a rewarded ad. */
        val adFreeUntilMillis: Long? = null,
        val isRewardedAdReady: Boolean = false,
        val isLoadingRewardedAd: Boolean = false,
    ) {
        val isRewardActive: Boolean get() = (adFreeUntilMillis ?: 0) > System.currentTimeMillis()
        val showsBanners: Boolean get() = isStarted && !isRewardActive
    }

    private val appContext = context.applicationContext
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private val adFreeUntilKey = longPreferencesKey("rewardedAdFreeUntil")
    private val firstLaunchKey = longPreferencesKey("appOpenAdFirstLaunch")
    private val appOpenLastShownKey = longPreferencesKey("appOpenAdLastShown")
    private val _state = MutableStateFlow(State())
    val state: StateFlow<State> = _state.asStateFlow()
    private var rewardedAd: RewardedAd? = null
    private var expiryRefresh: Job? = null

    /** From Firestore ([com.cobaltloom.loraviewer.data.settings.ApiSettingsRepository.appOpenAdsEnabled]);
     * off until it says otherwise. */
    var appOpenAdsEnabled = false
    private var firstLaunchMillis: Long? = null
    private var appOpenLastShownMillis: Long? = null
    private var appOpenAd: AppOpenAd? = null
    private var appOpenAdLoadedAtMillis = 0L
    private var isLoadingAppOpenAd = false
    private var isShowingAppOpenAd = false
    /** Set when the app is opened: the ad may be shown until then (epoch millis). */
    private var appOpenShowDeadlineMillis = 0L
    private var hasStarted = false
    private var stoppedAtMillis: Long? = null
    /** The activity in the foreground, to show the ad over. */
    private var currentActivity: Activity? = null

    init {
        scope.launch {
            val prefs = appContext.adsDataStore.data.first()
            _state.update { it.copy(adFreeUntilMillis = prefs[adFreeUntilKey]) }
            scheduleExpiryRefresh()
            appOpenLastShownMillis = prefs[appOpenLastShownKey]
            firstLaunchMillis = prefs[firstLaunchKey] ?: System.currentTimeMillis().also { now ->
                appContext.adsDataStore.edit { it[firstLaunchKey] = now }
            }
        }
    }

    fun start() {
        if (_state.value.isStarted) return
        MobileAds.initialize(appContext) {
            _state.update { it.copy(isStarted = true) }
            showAppOpenAdIfDue()
            loadRewardedAd()
        }
    }

    /** Launching, or coming back after [APP_OPEN_MIN_BACKGROUND_MILLIS] away, counts as opening the
     * app; a quick app switch doesn't. */
    fun onActivityStart(activity: Activity) {
        currentActivity = activity
        val now = System.currentTimeMillis()
        val isOpening = if (!hasStarted) {
            hasStarted = true
            true
        } else {
            stoppedAtMillis?.let { now - it >= APP_OPEN_MIN_BACKGROUND_MILLIS } ?: false
        }
        stoppedAtMillis = null
        if (!isOpening) return
        appOpenShowDeadlineMillis = now + APP_OPEN_SHOW_WINDOW_MILLIS
        // Before the SDK has started, [start] calls this once it has.
        if (_state.value.isStarted) showAppOpenAdIfDue()
    }

    fun onActivityStop() {
        stoppedAtMillis = System.currentTimeMillis()
        currentActivity = null
    }

    private fun isAppOpenAdAllowed(): Boolean {
        val now = System.currentTimeMillis()
        val firstLaunch = firstLaunchMillis ?: return false
        return appOpenAdsEnabled && APP_OPEN_UNIT_ID.isNotEmpty() && !_state.value.isRewardActive &&
            !isShowingAppOpenAd && now - firstLaunch >= APP_OPEN_GRACE_PERIOD_MILLIS &&
            appOpenLastShownMillis?.let { now - it >= APP_OPEN_MIN_INTERVAL_MILLIS } != false &&
            !hasRecentAlert(now)
    }

    private fun isWithinShowWindow() = System.currentTimeMillis() < appOpenShowDeadlineMillis

    /** Whether an altitude/proximity alert posted within [APP_OPEN_RECENT_ALERT_WINDOW_MILLIS] is
     * still in the notification shade: gliders are flying. */
    private fun hasRecentAlert(now: Long): Boolean {
        val manager = appContext.getSystemService(NotificationManager::class.java) ?: return false
        return manager.activeNotifications.any { now - it.postTime < APP_OPEN_RECENT_ALERT_WINDOW_MILLIS }
    }

    /** Shows the app-open ad if the app was just opened and nothing rules it out, loading it first
     * if needed; one that only arrives after [APP_OPEN_SHOW_WINDOW_MILLIS] is kept for the next opening. */
    private fun showAppOpenAdIfDue() {
        if (!isWithinShowWindow() || !isAppOpenAdAllowed()) return
        if (appOpenAd != null && System.currentTimeMillis() - appOpenAdLoadedAtMillis >= APP_OPEN_AD_MAX_AGE_MILLIS) {
            appOpenAd = null
        }
        val ad = appOpenAd
        if (ad == null) {
            if (isLoadingAppOpenAd) return
            isLoadingAppOpenAd = true
            AppOpenAd.load(appContext, APP_OPEN_UNIT_ID, AdRequest.Builder().build(), object : AppOpenAd.AppOpenAdLoadCallback() {
                override fun onAdLoaded(loaded: AppOpenAd) {
                    isLoadingAppOpenAd = false
                    appOpenAd = loaded
                    appOpenAdLoadedAtMillis = System.currentTimeMillis()
                    showAppOpenAdIfDue()
                }

                override fun onAdFailedToLoad(error: LoadAdError) {
                    isLoadingAppOpenAd = false
                }
            })
            return
        }
        val activity = currentActivity ?: return
        appOpenAd = null
        appOpenShowDeadlineMillis = 0L
        isShowingAppOpenAd = true
        val now = System.currentTimeMillis()
        appOpenLastShownMillis = now
        scope.launch { appContext.adsDataStore.edit { it[appOpenLastShownKey] = now } }
        ad.fullScreenContentCallback = object : FullScreenContentCallback() {
            override fun onAdDismissedFullScreenContent() {
                isShowingAppOpenAd = false
            }

            override fun onAdFailedToShowFullScreenContent(error: AdError) {
                isShowingAppOpenAd = false
            }
        }
        ad.show(activity)
    }

    fun loadRewardedAd() {
        if (rewardedAd != null || _state.value.isLoadingRewardedAd) return
        _state.update { it.copy(isLoadingRewardedAd = true) }
        RewardedAd.load(appContext, REWARDED_UNIT_ID, AdRequest.Builder().build(), object : RewardedAdLoadCallback() {
            override fun onAdLoaded(ad: RewardedAd) {
                rewardedAd = ad
                _state.update { it.copy(isRewardedAdReady = true, isLoadingRewardedAd = false) }
            }

            override fun onAdFailedToLoad(error: LoadAdError) {
                _state.update { it.copy(isRewardedAdReady = false, isLoadingRewardedAd = false) }
            }
        })
    }

    /** Shows the loaded rewarded ad; watching it to the end turns ads off for 24 h. */
    fun showRewardedAd(activity: Activity) {
        val ad = rewardedAd ?: return
        rewardedAd = null
        _state.update { it.copy(isRewardedAdReady = false) }
        ad.show(activity) {
            val until = System.currentTimeMillis() + REWARD_DURATION_MILLIS
            _state.update { it.copy(adFreeUntilMillis = until) }
            scope.launch { appContext.adsDataStore.edit { it[adFreeUntilKey] = until } }
            scheduleExpiryRefresh()
        }
        loadRewardedAd()
    }

    /** Re-emits the state when the reward runs out, so banners come back without a restart. */
    private fun scheduleExpiryRefresh() {
        expiryRefresh?.cancel()
        val remaining = (_state.value.adFreeUntilMillis ?: return) - System.currentTimeMillis()
        if (remaining <= 0) return
        expiryRefresh = scope.launch {
            delay(remaining + 1000)
            _state.update { it.copy(adFreeUntilMillis = null) }
        }
    }

    companion object {
        // Debug builds use Google's test ad units, so development never serves (or clicks) real ads.
        val BANNER_UNIT_ID =
            if (BuildConfig.DEBUG) "ca-app-pub-3940256099942544/9214589741"
            else "ca-app-pub-6754188955033183/5843014223"
        val REWARDED_UNIT_ID =
            if (BuildConfig.DEBUG) "ca-app-pub-3940256099942544/5224354917"
            else "ca-app-pub-6754188955033183/7667853902"
        /** Empty until the unit is created in AdMob; no app-open ad is requested while it is. */
        val APP_OPEN_UNIT_ID =
            if (BuildConfig.DEBUG) "ca-app-pub-3940256099942544/9257395921"
            else ""
        const val REWARD_DURATION_MILLIS = 24 * 3600 * 1000L

        // The app-open ad is meant to be rare and never in the way while gliders are flying.
        // Debug builds shorten these two so the ad can be checked right away.
        /** At most one per this long. */
        private val APP_OPEN_MIN_INTERVAL_MILLIS = if (BuildConfig.DEBUG) 60 * 1000L else 4 * 3600 * 1000L
        /** None in the first day after installing (or updating to the first version with it). */
        private val APP_OPEN_GRACE_PERIOD_MILLIS = if (BuildConfig.DEBUG) 0L else 24 * 3600 * 1000L
        /** Returning from the background counts as opening the app only after this long away. */
        private const val APP_OPEN_MIN_BACKGROUND_MILLIS = 60 * 1000L
        /** Shown only if it is ready this soon after opening; later it would interrupt the map. */
        private const val APP_OPEN_SHOW_WINDOW_MILLIS = 4 * 1000L
        /** AdMob app-open ads expire after 4 h. */
        private const val APP_OPEN_AD_MAX_AGE_MILLIS = 4 * 3600 * 1000L
        private const val APP_OPEN_RECENT_ALERT_WINDOW_MILLIS = 15 * 60 * 1000L

        @Volatile private var instance: AdManager? = null

        fun get(context: Context): AdManager =
            instance ?: synchronized(this) { instance ?: AdManager(context).also { instance = it } }
    }
}
