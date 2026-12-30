@_spi(PostHogInternal) import PostHog
#if os(iOS)
    import Flutter
    import UIKit
    import WebKit
#elseif os(macOS)
    import AppKit
    import FlutterMacOS
#endif

// A nil identity token sends the request unauthenticated, which a project requiring
// identity verification rejects server-side. Log the reason so that failure is greppable
// and distinct from a host that deliberately returned nil.
private func declinePushIdentity(_ completion: (String?) -> Void, _ reason: String) {
    print("[PostHog] Push subscription will be sent unauthenticated: \(reason)")
    completion(nil)
}

public class PosthogFlutterPlugin: NSObject, FlutterPlugin {
    #if os(iOS)
        // Occlusion episode protocol: a main-thread timer — independent of
        // Flutter's frame lifecycle, which can pause under a native cover —
        // pushes occlusion transitions to Dart and drives bridge captures.
        private(set) var occlusionTimer: Timer?
        private var isOccluded = false
        var bridgeEnabled = false
        // Whether the episode has delivered its first bridged frame.
        private var bridgeEpisodeStarted = false
        // End-transition debounce: ticks reading not-occluded while an episode is active.
        private var notOccludedTicks = 0
        // Whether the episode is being held open across a run of inactive reads.
        private var heldWhileInactive = false
        // Monotonic episode id, stamped into every push so Dart drops stale-episode work.
        private var occlusionEpisode = 0
        // Failed captures before the episode's first delivered frame; at the limit it
        // falls back (bridgeFailed). After first delivery, failures never demote.
        private var bridgeFailureStrikes = 0
        private static let bridgeFailureStrikeLimit = 3
        // Ticks a not-occluded read must repeat before it ends an episode. Both
        // the active and the inactive path debounce, and they have to agree.
        private static let endDebounceTicks = 1
    #endif

    static var instance: PosthogFlutterPlugin?
    var channel: FlutterMethodChannel?
    #if os(iOS)
        // Flutter buffers one message per channel until Dart installs a handler, so
        // on `channel` a replay state push would evict a waiting flags load.
        private var replayStateChannel: FlutterMethodChannel?
    #endif

    // Events built for the Dart beforeSend callbacks, keyed by uuid, until Dart
    // sends or drops them. Main-thread confined, like the channel callbacks.
    // An event whose callbacks haven't finished after builtEventTimeout is
    // dropped on the next build, so a callback that never completes can't
    // keep it in memory.
    // setup and close clear it, so a build can't be sent through a reconfigured SDK.
    private var builtEvents: [String: (event: PostHogEvent, builtAt: TimeInterval)] = [:]
    private static let builtEventTimeout: TimeInterval = 60

    private static let nativeBeforeSendLock = NSLock()
    private static var nativeBeforeSend: [BeforeSendBlock] = []
    private var featureFlagsSubscription: PostHogFeatureFlagsSubscription?
    #if os(iOS)
        private var replayNetworkStateUnsubscribe: (@Sendable () -> Void)?
    #endif

    // Dart's feature flags lifecycle, sent with setup, reset and close. Each
    // flags notification carries the one current when it fired, so Dart can
    // drop loads from before a reset or close.
    private let flagsGenerationLock = NSLock()
    private var flagsGenerationValue = 0
    private var flagsGeneration: Int {
        get {
            flagsGenerationLock.lock()
            defer { flagsGenerationLock.unlock() }
            return flagsGenerationValue
        }
        set {
            flagsGenerationLock.lock()
            flagsGenerationValue = newValue
            flagsGenerationLock.unlock()
        }
    }

    // Mint route for pushIdentityProvider, anchored to the engine whose setup()
    // installed the provider. A live owner is never displaced; provider-enabled
    // engines stay candidates so detach promotes the most recent survivor instead
    // of orphaning the route, and with none left it declines fast rather than
    // stalling the native 10s mint watchdog.
    //
    // Main-thread confined: the check-then-act on these fields relies on it.
    // Channel callbacks already arrive there; detach does not, so it hops.
    private static var pushChannelCandidates: [FlutterMethodChannel] = []
    private static var pushChannel: FlutterMethodChannel?

    /// Adds a native `beforeSend` block that runs on every event the PostHog iOS
    /// or macOS SDK sends, including the ones Dart never sees.
    ///
    /// Dart `PostHogConfig.beforeSend` callbacks run only on events captured from
    /// Dart. Events the native SDK captures itself, such as crashes, app
    /// lifecycle events, `$feature_flag_called`, `$identify` and session replay,
    /// reach only native blocks. Blocks run in the order they're added, after the
    /// Dart callbacks. Return the event, changed or not, to send it, or `nil` to
    /// drop it. No blocks are added by default.
    ///
    /// Add blocks before the SDK is set up: before `Posthog().setup()` runs in
    /// Dart, or before the plugin registers or you call `initPlugin()` when the SDK
    /// is set up from `Info.plist`. Blocks added later apply from the next setup.
    ///
    /// ```swift
    /// // AppDelegate.swift, before GeneratedPluginRegistrant.register(with: self)
    /// PosthogFlutterPlugin.addBeforeSend { event in
    ///     event.event == "Application Backgrounded" ? nil : event
    /// }
    /// ```
    public static func addBeforeSend(_ block: @escaping BeforeSendBlock) {
        nativeBeforeSendLock.lock()
        defer { nativeBeforeSendLock.unlock() }
        nativeBeforeSend.append(block)
    }

    public static func getInstance() -> PosthogFlutterPlugin? {
        instance
    }

    override init() {
        super.init()
        featureFlagsSubscription = PostHogSDK.shared.onFeatureFlags { [weak self] loaded in
            self?.featureFlagsDidUpdate(loaded)
        }
        #if os(iOS)
            replayNetworkStateUnsubscribe = PostHogSDK.shared.onSessionReplayNetworkCaptureStateChanged { [weak self] state in
                self?.pushReplayNetworkState(state)
            }
        #endif
    }

    deinit {
        featureFlagsSubscription?.unsubscribe()
        #if os(iOS)
            replayNetworkStateUnsubscribe?()
            replayNetworkStateUnsubscribe = nil
        #endif
        NotificationCenter.default.removeObserver(self)
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        let methodChannel: FlutterMethodChannel
        #if os(iOS)
            methodChannel = FlutterMethodChannel(name: "posthog_flutter", binaryMessenger: registrar.messenger())
        #elseif os(macOS)
            methodChannel = FlutterMethodChannel(name: "posthog_flutter", binaryMessenger: registrar.messenger)
        #endif
        let instance = PosthogFlutterPlugin()
        instance.channel = methodChannel
        #if os(iOS)
            instance.replayStateChannel = FlutterMethodChannel(
                name: "posthog_flutter/replay_state",
                binaryMessenger: registrar.messenger()
            )
        #endif
        PosthogFlutterPlugin.instance = instance
        // Setup already ran (an early `initPlugin()` or another engine) and settled the prewarm;
        // prewarming again would hold taps for a user who is opted out or disabled push-open capture.
        if PostHogSDK.shared.getDistinctId().isEmpty {
            prewarmPushNotificationOpenCapture()
            initPlugin()
        }
        registrar.addMethodCallDelegate(instance, channel: methodChannel)
        registrar.publish(instance)
        #if os(iOS)
            if !PostHogSDK.shared.getDistinctId().isEmpty {
                instance.pushCurrentReplayNetworkState()
            }
        #endif
    }

    func featureFlagsDidUpdate(_ loaded: PostHogFeatureFlagsLoaded) {
        var arguments = Self.featureFlagsLoadedMap(loaded)
        arguments["generation"] = flagsGeneration
        invokeFlutterMethod("onFeatureFlagsCallback", arguments: arguments)
    }

    private func updateFlagsGeneration(_ call: FlutterMethodCall) {
        if let generation = (call.arguments as? [String: Any])?["flagsGeneration"] as? Int {
            flagsGeneration = generation
        }
    }

    private static func featureFlagsLoadedMap(_ loaded: PostHogFeatureFlagsLoaded) -> [String: Any] {
        ["variants": loaded.variants, "errorsLoading": loaded.errorsLoading]
    }

    private let dispatchQueue = DispatchQueue(label: "com.posthog.PosthogFlutterPlugin",
                                              target: .global(qos: .utility))

    #if os(iOS)
        // An engine that never ran Dart setup() can't know that another one masks or turns off
        // network records, so the plugins share it. Kept until close.
        private static let restrictsNetworkRecordsLock = NSLock()
        private static var restrictsNetworkRecordsValue = false
        private static var restrictsNetworkRecords: Bool {
            get {
                restrictsNetworkRecordsLock.lock()
                defer { restrictsNetworkRecordsLock.unlock() }
                return restrictsNetworkRecordsValue
            }
            set {
                restrictsNetworkRecordsLock.lock()
                restrictsNetworkRecordsValue = newValue
                restrictsNetworkRecordsLock.unlock()
            }
        }

        var sessionReplayNetworkCaptureStateProvider: () -> PostHogSessionReplayNetworkCaptureState = {
            PostHogSDK.shared.sessionReplayNetworkCaptureState()
        }

        var wrapperNetworkRecordCapturer: (([String: Any], Date, PostHogWrapperNetworkStartMirrorState, Int?, Int?, Int?, UInt64?, UInt64?) -> Bool)?

        private func replayNetworkStateMap(_ captureState: PostHogSessionReplayNetworkCaptureState) -> [String: Any] {
            [
                "isActive": captureState.replayActive,
                "remoteNetworkTiming": captureState.remoteNetworkTimingEnabled,
                "remoteNetworkHeaders": captureState.remoteRecordHeaders,
                "remoteNetworkBodies": captureState.remoteRecordBody,
                "explicitlyStopped": captureState.explicitlyStopped,
                "replayActivationGeneration": captureState.replayActivationGeneration,
                "stopGeneration": captureState.stopGeneration,
                "lifecycleGeneration": captureState.lifecycleGeneration,
                "headersDisableGeneration": captureState.headersDisableGeneration,
                "bodyDisableGeneration": captureState.bodyDisableGeneration,
                "optedOut": captureState.optedOut,
            ]
        }

        private func pushReplayNetworkState(_ captureState: PostHogSessionReplayNetworkCaptureState) {
            let arguments = replayNetworkStateMap(captureState)
            DispatchQueue.main.async { [weak self] in
                self?.replayStateChannel?.invokeMethod("onSessionReplayStateChanged", arguments: arguments)
            }
        }

        /// Reads the state only when it is sent, so it can't follow a newer one from the listener.
        private func pushCurrentReplayNetworkState() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let arguments = self.replayNetworkStateMap(self.sessionReplayNetworkCaptureStateProvider())
                self.replayStateChannel?.invokeMethod("onSessionReplayStateChanged", arguments: arguments)
            }
        }
    #endif

    func drainDispatchQueueForTesting() {
        dispatchQueue.sync {}
    }

    /// A cold launch from a notification tap delivers the response about 150ms in, before Dart can
    /// reach `Posthog().setup()`. Registration runs inside `didFinishLaunchingWithOptions`, early
    /// enough for the native SDK to hold that response until setup() installs the integration.
    ///
    /// The Info.plist key is the only opt-out reachable this early. `setup()` releases an unwanted
    /// prewarm afterwards. Registration skips the prewarm when PostHog is already set up, since that
    /// setup() has already run and won't release it.
    private static func prewarmPushNotificationOpenCapture() {
        guard plistCapturePushNotificationOpened else { return }
        PostHogSDK.prewarmPushNotificationOpenCapture()
    }

    private static var plistCapturePushNotificationOpened: Bool {
        Bundle.main.object(forInfoDictionaryKey: "com.posthog.posthog.CAPTURE_PUSH_NOTIFICATION_OPENED") as? Bool ?? true
    }

    /// Sets up the PostHog iOS or macOS SDK from the `com.posthog.posthog.*` Info.plist keys.
    ///
    /// Plugin registration calls this for you, so most apps never need to. Call it yourself
    /// from `application(_:didFinishLaunchingWithOptions:)` when native code such as an App
    /// Intent can capture events before the Flutter engine starts: apps using the UIScene
    /// lifecycle register plugins only once a scene connects, and a background App Intent
    /// launch may not connect one. Does nothing when `com.posthog.posthog.AUTO_INIT` is `false` or
    /// `com.posthog.posthog.PROJECT_TOKEN` is missing, or when PostHog is already set up, so
    /// calling it early is safe and plugin registration then skips it.
    ///
    /// ```swift
    /// import posthog_flutter
    ///
    /// override func application(
    ///     _ application: UIApplication,
    ///     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    /// ) -> Bool {
    ///     PosthogFlutterPlugin.initPlugin()
    ///     return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    /// }
    /// ```
    public static func initPlugin() {
        // A second setup() is ignored natively but still resets debug logging to the Info.plist value.
        guard PostHogSDK.shared.getDistinctId().isEmpty else { return }
        let autoInit = Bundle.main.object(forInfoDictionaryKey: "com.posthog.posthog.AUTO_INIT") as? Bool ?? true
        if !autoInit {
            print("[PostHog] com.posthog.posthog.AUTO_INIT is disabled!")
            return
        }

        let projectToken = (Bundle.main.object(forInfoDictionaryKey: "com.posthog.posthog.PROJECT_TOKEN") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if projectToken.isEmpty {
            print("[PostHog] com.posthog.posthog.PROJECT_TOKEN must be provided!")
            return
        }

        let host = (Bundle.main.object(forInfoDictionaryKey: "com.posthog.posthog.POSTHOG_HOST") as? String ?? PostHogConfig.defaultHost)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let captureApplicationLifecycleEvents = Bundle.main.object(forInfoDictionaryKey: "com.posthog.posthog.CAPTURE_APPLICATION_LIFECYCLE_EVENTS") as? Bool ?? true
        let debug = Bundle.main.object(forInfoDictionaryKey: "com.posthog.posthog.DEBUG") as? Bool ?? false
        // Push flags default ON natively and setup() no-ops a second call, so a later
        // Dart-side opt-out can never reach the SDK — the plist is the only opt-out here.
        let capturePushNotificationSubscriptions = Bundle.main.object(forInfoDictionaryKey: "com.posthog.posthog.CAPTURE_PUSH_NOTIFICATION_SUBSCRIPTIONS") as? Bool ?? true

        setupPostHog([
            "projectToken": projectToken,
            "host": host,
            "captureApplicationLifecycleEvents": captureApplicationLifecycleEvents,
            "debug": debug,
            "capturePushNotificationSubscriptions": capturePushNotificationSubscriptions,
            "capturePushNotificationOpened": plistCapturePushNotificationOpened,
        ])
    }

    /// Returns a `beforeSend` block that adds `$flutter_version` to the
    /// `Application Installed` and `Application Updated` events, or `nil` when
    /// setup carries no `flutterVersion` (Info.plist auto-init, Flutter < 3.32).
    ///
    /// Native lifecycle events never pass through Dart, so the version Dart
    /// reports at setup is added here, once per app build.
    static func flutterVersionBeforeSend(_ posthogConfig: [String: Any]) -> BeforeSendBlock? {
        guard let flutterVersion = posthogConfig["flutterVersion"] as? String, !flutterVersion.isEmpty else {
            return nil
        }
        return { event in
            if event.event == "Application Installed" || event.event == "Application Updated" {
                event.properties["$flutter_version"] = flutterVersion
            }
            return event
        }
    }

    // `anchor` is the engine that called setup(); the static `instance` is only the
    // Info.plist auto-setup fallback. Resolving from `instance` would bind the mint
    // route to whichever engine registered last. Both are nil when the app calls
    // initPlugin() before any engine registers; the Info.plist path needs neither.
    static func setupPostHog(_ posthogConfig: [String: Any], anchor: PosthogFlutterPlugin? = nil) {
        let instance = anchor ?? PosthogFlutterPlugin.instance
        let projectToken = (posthogConfig["projectToken"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if projectToken.isEmpty {
            print("[PostHog] projectToken must be provided!")
            return
        }

        let normalizedHost = (posthogConfig["host"] as? String ?? PostHogConfig.defaultHost)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let host = normalizedHost.isEmpty ? PostHogConfig.defaultHost : normalizedHost

        let config = PostHogConfig(
            projectToken: projectToken,
            host: host
        )
        config.captureScreenViews = false

        if let captureApplicationLifecycleEvents = posthogConfig["captureApplicationLifecycleEvents"] as? Bool {
            config.captureApplicationLifecycleEvents = captureApplicationLifecycleEvents
        }
        if let debug = posthogConfig["debug"] as? Bool {
            config.debug = debug
        }
        if let flushAt = posthogConfig["flushAt"] as? Int {
            config.flushAt = flushAt
        }
        if let maxQueueSize = posthogConfig["maxQueueSize"] as? Int {
            config.maxQueueSize = maxQueueSize
        }
        if let maxBatchSize = posthogConfig["maxBatchSize"] as? Int {
            config.maxBatchSize = maxBatchSize
        }
        if let flushInterval = posthogConfig["flushInterval"] as? Int {
            config.flushIntervalSeconds = Double(flushInterval)
        }
        if let sendFeatureFlagEvents = posthogConfig["sendFeatureFlagEvents"] as? Bool {
            config.sendFeatureFlagEvent = sendFeatureFlagEvents
        }
        if let preloadFeatureFlags = posthogConfig["preloadFeatureFlags"] as? Bool {
            config.preloadFeatureFlags = preloadFeatureFlags
        }
        if let evaluationContexts = posthogConfig["evaluationContexts"] as? [String] {
            config.evaluationContexts = evaluationContexts
        }
        if let featureFlagRequestMaxRetries = posthogConfig["featureFlagRequestMaxRetries"] as? Int {
            config.featureFlagRequestMaxRetries = featureFlagRequestMaxRetries
        }
        if let optOut = posthogConfig["optOut"] as? Bool {
            config.optOut = optOut
        }
        if let disableGeoIp = posthogConfig["disableGeoIp"] as? Bool {
            config.disableGeoIp = disableGeoIp
        }

        if let personProfiles = posthogConfig["personProfiles"] as? String {
            switch personProfiles {
            case "never":
                config.personProfiles = .never
            case "always":
                config.personProfiles = .always
            case "identifiedOnly":
                config.personProfiles = .identifiedOnly
            default:
                break
            }
        }
        if let compression = posthogConfig["compression"] as? String {
            switch compression {
            case "gzip":
                config.compression = .gzip
            case "none":
                config.compression = .none
            default:
                break
            }
        }
        if let captureAiCompression = posthogConfig["captureAiCompression"] as? String {
            switch captureAiCompression {
            case "gzip":
                config.captureAiCompression = .gzip
            case "none":
                config.captureAiCompression = .none
            default:
                break
            }
        }
        if let captureAiMaxQueueSize = posthogConfig["captureAiMaxQueueSize"] as? Int {
            config.captureAiMaxQueueSize = captureAiMaxQueueSize
        }
        if let captureAiTimeoutSeconds = posthogConfig["captureAiTimeoutSeconds"] as? Int {
            config.captureAiTimeout = TimeInterval(captureAiTimeoutSeconds)
        }
        if let captureAiMaxEventBytes = posthogConfig["captureAiMaxEventBytes"] as? Int {
            config.captureAiMaxEventBytes = captureAiMaxEventBytes
        }
        if let dataMode = posthogConfig["dataMode"] as? String {
            switch dataMode {
            case "wifi":
                config.dataMode = .wifi
            case "any":
                config.dataMode = .any
            default:
                break
            }
        }
        #if os(iOS)
            if let rageClickConfigMap = posthogConfig["rageClickConfig"] as? [String: Any] {
                if let enabled = rageClickConfigMap["enabled"] as? Bool {
                    config.rageClickConfig.enabled = enabled
                }
                if let thresholdPoints = rageClickConfigMap["thresholdPoints"] as? NSNumber {
                    config.rageClickConfig.thresholdPoints = CGFloat(thresholdPoints.doubleValue)
                }
                if let timeoutInterval = rageClickConfigMap["timeoutInterval"] as? NSNumber {
                    config.rageClickConfig.timeoutInterval = timeoutInterval.doubleValue
                }
                if let minimumTapCount = rageClickConfigMap["minimumTapCount"] as? NSNumber {
                    config.rageClickConfig.minimumTapCount = minimumTapCount.intValue
                }
            }

            // configure session replay
            if let sessionReplay = posthogConfig["sessionReplay"] as? Bool {
                config.sessionReplay = sessionReplay
            }
            // disabled since Dart has native libs such as http/dio and dont use the ios URLSession
            config.sessionReplayConfig.captureNetworkTelemetry = false

            if let sessionReplayConfigMap = posthogConfig["sessionReplayConfig"] as? [String: Any] {
                config.sessionReplayConfig.captureTouches = sessionReplayConfigMap["captureTouches"] as? Bool ?? true
                if let sampleRate = sessionReplayConfigMap["sampleRate"] as? NSNumber {
                    config.sessionReplayConfig.sampleRate = sampleRate
                }
                if let throttleDelayMs = sessionReplayConfigMap["throttleDelayMs"] as? NSNumber {
                    config.sessionReplayConfig.throttleDelay = throttleDelayMs.doubleValue / 1000
                }
                let captureNativeScreens =
                    sessionReplayConfigMap["captureNativeScreens"] as? Bool ?? false
                // Unconditional: only bridged captures read these, so a runtime
                // bridge toggle honors them.
                if let maskAllTexts = sessionReplayConfigMap["maskAllTexts"] as? Bool {
                    config.sessionReplayConfig.maskAllTextInputs = maskAllTexts
                }
                if let maskAllImages = sessionReplayConfigMap["maskAllImages"] as? Bool {
                    config.sessionReplayConfig.maskAllImages = maskAllImages
                }
                // Ignores sessionReplay: startSessionRecording() can turn replay on later.
                if captureNativeScreens {
                    instance?.startOcclusionDetector()
                } else {
                    instance?.disableOcclusionDetector()
                }
            }

            // configure surveys
            let surveys: Bool = posthogConfig["surveys"] as? Bool ?? false
            config.surveys = surveys
            if surveys, let instance {
                // if surveys are enabled, assign this instance as the survey delegate (we'll take over rendering)
                config.surveysConfig.surveysDelegate = instance
            }
        #endif

        // Configure error tracking
        if let errorConfig = posthogConfig["errorTrackingConfig"] as? [String: Any] {
            // autoCapture is only available on iOS, macOS, and tvOS
            #if os(iOS) || os(macOS) || os(tvOS)
                if let captureNativeExceptions = errorConfig["captureNativeExceptions"] as? Bool {
                    config.errorTrackingConfig.autoCapture = captureNativeExceptions
                }
            #endif

            // inApp configuration works across all platforms (including manual capture)
            if let inAppIncludes = errorConfig["inAppIncludes"] as? [String] {
                config.errorTrackingConfig.inAppIncludes.append(contentsOf: inAppIncludes)
            }
            if let inAppExcludes = errorConfig["inAppExcludes"] as? [String] {
                config.errorTrackingConfig.inAppExcludes.append(contentsOf: inAppExcludes)
            }
            if let inAppByDefault = errorConfig["inAppByDefault"] as? Bool {
                config.errorTrackingConfig.inAppByDefault = inAppByDefault
            }

            if let exceptionSteps = errorConfig["exceptionSteps"] as? [String: Any] {
                if let enabled = exceptionSteps["enabled"] as? Bool {
                    config.errorTrackingConfig.exceptionSteps.enabled = enabled
                }
                if let maxBytes = exceptionSteps["maxBytes"] as? Int {
                    config.errorTrackingConfig.exceptionSteps.maxBytes = maxBytes
                }
            }
        }

        // Configure logs (beforeSend runs Dart-side). Each field is only present
        // when the user set it; unset fields keep native defaults.
        if let logsConfig = posthogConfig["logs"] as? [String: Any] {
            if let serviceName = logsConfig["serviceName"] as? String {
                config.logs.serviceName = serviceName
            }
            if let serviceVersion = logsConfig["serviceVersion"] as? String {
                config.logs.serviceVersion = serviceVersion
            }
            if let environment = logsConfig["environment"] as? String {
                config.logs.environment = environment
            }
            if let resourceAttributes = logsConfig["resourceAttributes"] as? [String: Any] {
                config.logs.resourceAttributes = resourceAttributes
            }
            if let flushIntervalSeconds = logsConfig["flushIntervalSeconds"] as? Int {
                config.logs.flushIntervalSeconds = TimeInterval(flushIntervalSeconds)
            }
            if let flushAt = logsConfig["flushAt"] as? Int {
                config.logs.flushAt = flushAt
            }
            if let maxBatchSize = logsConfig["maxBatchSize"] as? Int {
                config.logs.maxBatchSize = maxBatchSize
            }
            if let maxBufferSize = logsConfig["maxBufferSize"] as? Int {
                config.logs.maxBufferSize = maxBufferSize
            }
            if let rateCapMaxLogs = logsConfig["rateCapMaxLogs"] as? Int {
                config.logs.rateCapMaxLogs = rateCapMaxLogs
            }
            if let rateCapWindowSeconds = logsConfig["rateCapWindowSeconds"] as? Int {
                config.logs.rateCapWindowSeconds = TimeInterval(rateCapWindowSeconds)
            }
        }

        // Bootstrap precedence and flag layering live in the native SDK; forward values only.
        if let bootstrap = posthogConfig["bootstrap"] as? [String: Any] {
            let bootstrapConfig = PostHogBootstrapConfig()
            bootstrapConfig.distinctId = bootstrap["distinctId"] as? String
            if let isIdentifiedId = bootstrap["isIdentifiedId"] as? Bool {
                bootstrapConfig.isIdentifiedId = isIdentifiedId
            }
            bootstrapConfig.featureFlags = bootstrap["featureFlags"] as? [String: Any]
            bootstrapConfig.featureFlagPayloads = bootstrap["featureFlagPayloads"] as? [String: Any]
            config.bootstrap = bootstrapConfig
        }

        #if os(iOS) || os(macOS)
            if let capturePushNotificationSubscriptions = posthogConfig["capturePushNotificationSubscriptions"] as? Bool {
                config.capturePushNotificationSubscriptions = capturePushNotificationSubscriptions
            }
            if let capturePushNotificationOpened = posthogConfig["capturePushNotificationOpened"] as? Bool {
                config.capturePushNotificationOpened = capturePushNotificationOpened
            }
        #endif

        if posthogConfig["pushIdentityProviderEnabled"] as? Bool == true {
            // Anchor only if unowned: a live owner is never displaced by a secondary
            // engine's setup(). Every provider-enabled engine is kept as a candidate
            // so detach can promote a survivor instead of orphaning the route.
            if let channel = instance?.channel,
               !PosthogFlutterPlugin.pushChannelCandidates.contains(where: { $0 === channel })
            {
                PosthogFlutterPlugin.pushChannelCandidates.append(channel)
            }
            if PosthogFlutterPlugin.pushChannel == nil {
                PosthogFlutterPlugin.pushChannel = instance?.channel
            }
            // Resolved at call time, not captured: the native SDK holds this closure
            // for the process lifetime, so binding it to the setup-time instance
            // would go dead once a new engine attaches.
            config.pushIdentityProvider = { distinctId, appId, completion in
                DispatchQueue.main.async {
                    guard let channel = PosthogFlutterPlugin.pushChannel else {
                        declinePushIdentity(completion, "no Flutter engine attached")
                        return
                    }
                    channel.invokeMethod(
                        "pushIdentityProvider",
                        arguments: ["distinctId": distinctId, "appId": appId]
                    ) { res in
                        if let token = res as? String {
                            completion(token)
                        } else if let error = res as? FlutterError {
                            declinePushIdentity(
                                completion,
                                "pushIdentityProvider threw: \(error.code) \(error.message ?? "")"
                            )
                        } else if (res as AnyObject?) === (FlutterMethodNotImplemented as AnyObject) {
                            declinePushIdentity(
                                completion,
                                "pushIdentityProvider not implemented on the Dart side"
                            )
                        } else if res == nil || res is NSNull {
                            completion(nil)
                        } else {
                            declinePushIdentity(
                                completion,
                                "pushIdentityProvider returned a non-String reply"
                            )
                        }
                    }
                }
            }
        }

        nativeBeforeSendLock.lock()
        let beforeSend = [flutterVersionBeforeSend(posthogConfig)].compactMap { $0 } + nativeBeforeSend
        nativeBeforeSendLock.unlock()
        if !beforeSend.isEmpty {
            config.setBeforeSend(beforeSend)
        }

        // Flutter apps translate in Dart, so the app bundle doesn't say what's shown
        config.detectAppLanguage = false

        // Update SDK name and version
        postHogSdkName = "posthog-flutter"
        postHogVersion = postHogFlutterVersion

        PostHogSDK.shared.setup(config)
    }

    private var surveyPresentationId: String?
    private var currentSurvey: PostHogDisplaySurvey?
    private var onSurveyShownCallback: OnPostHogSurveyShown?
    private var onSurveyResponseCallback: OnPostHogSurveyResponse?
    private var onSurveyClosedCallback: OnPostHogSurveyClosed?

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "setup":
            updateFlagsGeneration(call)
            setup(call, result: result)
        case "getFeatureFlag":
            getFeatureFlag(call, result: result)
        case "isFeatureEnabled":
            isFeatureEnabled(call, result: result)
        case "getFeatureFlagResult":
            getFeatureFlagResult(call, result: result)
        case "getAllFeatureFlags":
            getAllFeatureFlags(result)
        case "identify":
            identify(call, result: result)
        case "setPersonProperties":
            setPersonProperties(call, result: result)
        case "capture":
            capture(call, result: result)
        case "captureAi":
            captureAi(call, result: result)
        case "screen":
            screen(call, result: result)
        case "buildEvent":
            buildEvent(call, result: result)
        case "sendBuiltEvent":
            sendBuiltEvent(call, result: result)
        case "discardBuiltEvent":
            discardBuiltEvent(call, result: result)
        case "captureLog":
            captureLog(call, result: result)
        case "alias":
            alias(call, result: result)
        case "captureFeatureView":
            captureFeatureView(call, result: result)
        case "captureFeatureInteraction":
            captureFeatureInteraction(call, result: result)
        case "distinctId":
            distinctId(result)
        case "reset":
            updateFlagsGeneration(call)
            reset(result)
        case "enable":
            enable(result)
        case "disable":
            disable(result)
        case "isOptOut":
            isOptOut(result)
        case "debug":
            debug(call, result: result)
        case "reloadFeatureFlags":
            reloadFeatureFlags(result)
        case "setPersonPropertiesForFlags":
            setPersonPropertiesForFlags(call, result: result)
        case "resetPersonPropertiesForFlags":
            resetPersonPropertiesForFlags(result)
        case "setGroupPropertiesForFlags":
            setGroupPropertiesForFlags(call, result: result)
        case "resetGroupPropertiesForFlags":
            resetGroupPropertiesForFlags(call, result: result)
        case "group":
            group(call, result: result)
        case "register":
            register(call, result: result)
        case "unregister":
            unregister(call, result: result)
        case "registerOptions":
            registerOptions(call, result: result)
        case "unregisterOptions":
            unregisterOptions(call, result: result)
        case "setAppLanguage":
            PostHogSDK.shared.setAppLanguage((call.arguments as? [String: Any])?["language"] as? String)
            result(nil)
        case "flush":
            flush(result)
        case "captureException":
            captureException(call, result: result)
        case "addExceptionStep":
            addExceptionStep(call, result: result)
        case "close":
            updateFlagsGeneration(call)
            close(result)
        case "sendMetaEvent":
            sendMetaEvent(call, result: result)
        case "sendNetworkEvent":
            sendNetworkEvent(call, result: result)
        case "sendFullSnapshot":
            sendFullSnapshot(call, result: result)
        case "captureNativeScreenshots":
            captureNativeScreenshots(call, result: result)
        case "enableNativeBridge":
            #if os(iOS)
                let episode = (call.arguments as? [String: Any])?["episode"] as? Int
                DispatchQueue.main.async {
                    // Episode-scoped: a stale enable must not re-arm the bridge
                    // for an episode Dart never handed off.
                    let accepted = self.isOccluded
                        && episode == self.occlusionEpisode
                        && PostHogSDK.shared.isSessionReplayActive()
                    if accepted {
                        self.bridgeEnabled = true
                        self.nudgeOcclusionDetector()
                    }
                    result(accepted)
                }
            #else
                result(false)
            #endif
        case "setCaptureNativeScreens":
            #if os(iOS)
                let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool ?? false
                if enabled {
                    startOcclusionDetector()
                } else {
                    disableOcclusionDetector()
                }
            #endif
            result(nil)
        case "isSessionReplayActive":
            isSessionReplayActive(result: result)
        case "getSessionReplayState":
            getSessionReplayState(result: result)
        case "startSessionRecording":
            startSessionRecording(call, result: result)
        case "stopSessionRecording":
            stopSessionRecording(result: result)
        case "getSessionId":
            getSessionId(result: result)
        case "getTracingIds":
            getTracingIds(result: result)
        case "openUrl":
            openUrl(call, result: result)
        case "surveyAction":
            #if os(iOS)
                handleSurveyAction(call, result: result)
            #else
                // surveys only supported on iOS
                result(nil)
            #endif
        case "registerPushNotificationToken":
            registerPushNotificationToken(call, result: result)
        case "unregisterPushNotificationToken":
            unregisterPushNotificationToken(result)
        case "capturePushNotificationOpened":
            capturePushNotificationOpened(call, result: result)
        default:
            result(FlutterMethodNotImplemented)
        }
    }
}

#if os(iOS)

    // MARK: - PostHogSurveysDelegate

    extension PosthogFlutterPlugin: PostHogSurveysDelegate {
        public var supportsSurveyResume: Bool { true }

        public func renderSurvey(
            _ survey: PostHogDisplaySurvey,
            onSurveyShown: @escaping OnPostHogSurveyShown,
            onSurveyResponse: @escaping OnPostHogSurveyResponse,
            onSurveyClosed: @escaping OnPostHogSurveyClosed
        ) {
            // Store the callbacks and survey for later use
            let presentation = UUID().uuidString
            surveyPresentationId = presentation
            currentSurvey = survey
            onSurveyShownCallback = onSurveyShown
            onSurveyResponseCallback = onSurveyResponse
            onSurveyClosedCallback = onSurveyClosed

            // We don't need to handle the result here
            // All responses will come through the surveyResponse method
            DispatchQueue.main.async { [weak self] in
                guard let self, self.surveyPresentationId == presentation else { return }
                var arguments = survey.toDict()
                arguments["presentationId"] = presentation
                self.channel?.invokeMethod("showSurvey", arguments: arguments)
            }
        }

        public func cleanupSurveys() {
            // Reset all survey-related state when the survey feature is stopped
            surveyPresentationId = nil
            currentSurvey = nil
            onSurveyShownCallback = nil
            onSurveyResponseCallback = nil
            onSurveyClosedCallback = nil

            // Notify Flutter side that surveys have been cleaned up
            invokeFlutterMethod("hideSurveys", arguments: nil)
        }

        private func handleSurveyAction(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
            guard let args = call.arguments as? [String: Any],
                  let type = args["type"] as? String
            else {
                result(FlutterError(code: "InvalidArguments", message: "Invalid survey action arguments", details: nil))
                return
            }

            guard let survey = currentSurvey,
                  let presentation = surveyPresentationId,
                  args["presentationId"] as? String == presentation
            else {
                result(FlutterError(code: "SurveyInvalidated", message: "Survey presentation is no longer active", details: nil))
                return
            }

            switch type {
            case "shown":
                onSurveyShownCallback?(survey)
            case "response":
                if let index = args["index"] as? Int,
                   index >= 0, index < survey.questions.count
                {
                    let question = survey.questions[index]
                    let responsePayload = args["response"]

                    // Create PostHogSurveyResponse based on question type
                    var surveyResponse: PostHogSurveyResponse

                    switch question {
                    case is PostHogDisplayLinkQuestion:
                        // For link questions
                        let boolValue = responsePayload as? Bool ?? false
                        surveyResponse = .link(boolValue)

                    case is PostHogDisplayRatingQuestion:
                        // For rating questions
                        let ratingValue = responsePayload as? Int
                        surveyResponse = .rating(ratingValue)

                    case let choiceQuestion as PostHogDisplayChoiceQuestion:
                        // For single/multiple choice questions
                        var selectedOptions: [String]? = nil

                        if choiceQuestion.isMultipleChoice {
                            // Multiple choice: accept array directly from Flutter.
                            // An empty list is a skipped optional question, same as nil.
                            selectedOptions = responsePayload as? [String]
                            if selectedOptions?.isEmpty == true {
                                selectedOptions = nil
                            }
                            surveyResponse = .multipleChoice(selectedOptions)
                        } else {
                            // Single choice: Flutter sends as a list with one element
                            selectedOptions = responsePayload as? [String]
                            surveyResponse = .singleChoice(selectedOptions?.first)
                        }

                    default:
                        // Default to open text question
                        let textValue = responsePayload as? String
                        surveyResponse = .openEnded(textValue)
                    }

                    // Call the callback with the constructed response
                    if let nextQuestion = onSurveyResponseCallback?(survey, index, surveyResponse) {
                        result(["nextIndex": nextQuestion.questionIndex,
                                "isSurveyCompleted": nextQuestion.isSurveyCompleted])
                        return
                    }
                }
            case "closed":
                onSurveyClosedCallback?(survey)
                // Clear the callbacks after survey is closed
                surveyPresentationId = nil
                currentSurvey = nil
                onSurveyShownCallback = nil
                onSurveyResponseCallback = nil
                onSurveyClosedCallback = nil
            default:
                break
            }

            result(nil)
        }
    }

#endif

extension PosthogFlutterPlugin {
    private func captureNativeScreenshots(_ call: FlutterMethodCall,
                                          result: @escaping FlutterResult)
    {
        #if os(iOS)
            guard let args = call.arguments as? [String: Any],
                  let views = args["views"] as? [[String: Int]]
            else {
                result([])
                return
            }
            captureNextNative(views: views, index: 0, acc: []) { results in
                result(results)
            }
        #else
            result([])
        #endif
    }

    #if os(iOS)
        private func captureOneNative(x: Int, y: Int, width: Int, height: Int,
                                      onResult: @escaping (FlutterStandardTypedData?) -> Void)
        {
            DispatchQueue.main.async {
                guard let window = self.captureWindow() else {
                    onResult(nil)
                    return
                }

                // If a native VC is presented over Flutter (paywall, system sheet,
                // etc.) Flutter has no widget rects for it, so capturing would
                // include unmasked native content. Fall back to Flutter-only.
                if window.rootViewController?.presentedViewController != nil {
                    onResult(nil)
                    return
                }

                let cropRect = CGRect(x: x, y: y, width: width, height: height)
                    .intersection(window.bounds)
                guard !cropRect.isNull, !cropRect.isEmpty else {
                    onResult(nil)
                    return
                }

                // Only reveal a web view that the capture rect fully covers, and
                // snapshot only the crop region. Requiring containment (not mere
                // intersection) stops a neighboring MASKED web view that overlaps
                // this captured view's rect from being snapshotted and leaked.
                if let webView = self.findWKWebView(in: window, containedBy: cropRect) {
                    let config = WKSnapshotConfiguration()
                    config.rect = webView.convert(cropRect, from: nil).intersection(webView.bounds)
                    guard !config.rect.isNull, !config.rect.isEmpty else {
                        onResult(nil)
                        return
                    }
                    webView.takeSnapshot(with: config) { snapshotImage, error in
                        guard error == nil, let snapshotImage = snapshotImage else {
                            onResult(nil)
                            return
                        }
                        onResult(self.imageToRawRgba(snapshotImage).map(FlutterStandardTypedData.init(bytes:)))
                    }
                    return
                }

                // No WKWebView found for the captured rect. Returning nil here
                // keeps this safe: drawHierarchy over the full window would
                // include any masked CALayer-backed platform view overlapping
                // the crop region and leak it into replay.
                onResult(nil)
            }
        }

        private func captureNextNative(views: [[String: Int]], index: Int,
                                       acc: [FlutterStandardTypedData?],
                                       completion: @escaping ([FlutterStandardTypedData?]) -> Void)
        {
            guard index < views.count else {
                completion(acc)
                return
            }
            let v = views[index]
            let x = v["x"] ?? 0
            let y = v["y"] ?? 0
            let width = v["width"] ?? 0
            let height = v["height"] ?? 0
            captureOneNative(x: x, y: y, width: width, height: height) { bytes in
                self.captureNextNative(views: views, index: index + 1, acc: acc + [bytes], completion: completion)
            }
        }

        private func imageToRawRgba(_ image: UIImage) -> Data? {
            guard let cgImage = image.cgImage else { return nil }
            // image.size is in points; cgImage.width/height are physical pixels (2×/3× on Retina).
            // Dart decodes at logical-pixel dimensions, so the buffer must be point-sized.
            let width = Int(image.size.width)
            let height = Int(image.size.height)
            let bytesPerRow = width * 4
            var buffer = [UInt8](repeating: 0, count: height * bytesPerRow)
            guard let context = CGContext(
                data: &buffer,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return nil }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            return Data(buffer)
        }

        private func captureWindow() -> UIWindow? {
            let windows = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
            // Prefer the window hosting Flutter: the key window can be a
            // foreign overlay (or the occluding screen itself), and searching
            // it would miss the platform views embedded in the Flutter tree.
            return windows.first(where: {
                Self.containsFlutterViewController($0.rootViewController)
            })
                ?? windows.first(where: \.isKeyWindow)
                ?? UIApplication.shared.windows.first
        }

        private func findWKWebView(in view: UIView, containedBy rect: CGRect) -> WKWebView? {
            if let webView = view as? WKWebView {
                let frameInWindow = webView.convert(webView.bounds, to: nil)
                // 1pt slack absorbs rounding between Flutter's rect and the native frame.
                if rect.insetBy(dx: -1, dy: -1).contains(frameInWindow) {
                    return webView
                }
            }
            for sub in view.subviews {
                if let found = findWKWebView(in: sub, containedBy: rect) {
                    return found
                }
            }
            return nil
        }
    #endif

    // The occlusion timer retains its closure until invalidated; without this
    // it would survive engine detach and push zombie occlusion events.
    public func detachFromEngine(for _: FlutterPluginRegistrar) {
        if let channel = channel {
            // Detach runs on whichever thread releases the engine. Capturing the
            // channel keeps it alive across the hop, so `===` can't match a
            // recycled address.
            DispatchQueue.main.async {
                PosthogFlutterPlugin.pushChannelCandidates.removeAll { $0 === channel }
                if PosthogFlutterPlugin.pushChannel === channel {
                    // Promote the most recent surviving provider-enabled engine (nil when none).
                    PosthogFlutterPlugin.pushChannel = PosthogFlutterPlugin.pushChannelCandidates.last
                }
            }
        }
        let detachingInstance = self
        if Thread.isMainThread {
            if PosthogFlutterPlugin.instance === detachingInstance {
                PosthogFlutterPlugin.instance = nil
            }
        } else {
            DispatchQueue.main.async {
                if PosthogFlutterPlugin.instance === detachingInstance {
                    PosthogFlutterPlugin.instance = nil
                }
            }
        }
        #if os(iOS)
            replayNetworkStateUnsubscribe?()
            replayNetworkStateUnsubscribe = nil
            DispatchQueue.main.async { [weak self] in
                self?.stopOcclusionDetector()
            }
        #endif
    }

    #if os(iOS)
        func startOcclusionDetector() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.occlusionTimer == nil else { return }
                let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                    self?.occlusionTick()
                }
                RunLoop.main.add(timer, forMode: .common)
                self.occlusionTimer = timer
                // Event-driven nudge: an own-window paywall (Superwall-style) is
                // caught within a frame, not on the next poll, so covered frames
                // don't leak at episode start. Same-window modal has no global
                // hook, so it still relies on the ~1 s poll.
                for name in [UIWindow.didBecomeVisibleNotification, UIWindow.didBecomeKeyNotification] {
                    NotificationCenter.default.addObserver(
                        self,
                        selector: #selector(self.nudgeOcclusionDetector),
                        name: name,
                        object: nil
                    )
                }
            }
        }

        func stopOcclusionDetector() {
            heldWhileInactive = false
            notOccludedTicks = 0
            occlusionTimer?.invalidate()
            occlusionTimer = nil
            NotificationCenter.default.removeObserver(self, name: UIWindow.didBecomeVisibleNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: UIWindow.didBecomeKeyNotification, object: nil)
        }

        /// For a setup() re-run that drops the feature: unlike a bare stop,
        /// ends any active episode, otherwise Dart never learns and keeps its
        /// capture suppressed.
        func disableOcclusionDetector() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.stopOcclusionDetector()
                if self.isOccluded || self.bridgeEnabled {
                    self.isOccluded = false
                    self.bridgeEnabled = false
                    self.bridgeEpisodeStarted = false
                    self.bridgeFailureStrikes = 0
                    self.pushOcclusionEvent(occluded: false)
                }
            }
        }

        // Notifications fire on main; the guard drops a stray one after stop.
        @objc private func nudgeOcclusionDetector() {
            guard occlusionTimer != nil else { return }
            occlusionTick()
        }

        private func pushOcclusionEvent(occluded: Bool, bridgeFailed: Bool = false) {
            channel?.invokeMethod(
                "onNativeOcclusionChanged",
                arguments: [
                    "occluded": occluded,
                    "episode": occlusionEpisode,
                    "bridgeFailed": bridgeFailed,
                ]
            )
        }

        private func occlusionTick() {
            // Freeze while not active: the SDK only snapshots foreground-active
            // windows, so every capture would fail and burn the episode's
            // pre-first-frame strikes during app switches or backgrounding.
            guard UIApplication.shared.applicationState == .active else {
                return
            }
            guard PostHogSDK.shared.isSessionReplayActive() else {
                if isOccluded || bridgeEnabled {
                    // Replay reads inactive across a session boundary — reset(),
                    // or a close()/setup() pair — until its flags reload lands, and
                    // that is not the episode ending. Ending here would lift Dart's
                    // capture suppression under a live native cover. Unbounded on
                    // purpose: nothing is captured while replay is off, so the hold
                    // costs no frames, and the cover going away ends the episode
                    // either way.
                    if Self.isFlutterOccluded() {
                        heldWhileInactive = true
                        // A blip seen before the hold is deliberately not carried
                        // across it, so it cannot signal a cover swap later.
                        notOccludedTicks = 0
                        return
                    } else if notOccludedTicks < Self.endDebounceTicks {
                        // The same end-debounce the active path applies, because a
                        // native→native handoff's first not-occluded read can land
                        // on either side of the boundary.
                        notOccludedTicks += 1
                        return
                    }
                    isOccluded = false
                    bridgeEnabled = false
                    bridgeEpisodeStarted = false
                    bridgeFailureStrikes = 0
                    // Dart must learn the episode ended, otherwise the next
                    // occluded=true push looks like unchanged state.
                    pushOcclusionEvent(occluded: false)
                }
                heldWhileInactive = false
                return
            }
            let resumedFromHold = heldWhileInactive
            heldWhileInactive = false
            let occluded = Self.isFlutterOccluded()
            // Debounce END only: a native→native handoff briefly reads
            // not-occluded; ending the episode there would flash a stale frame.
            if !occluded, isOccluded, notOccludedTicks < Self.endDebounceTicks {
                notOccludedTicks += 1
                return
            }
            // Occluded again after a blip = the cover was swapped. The old
            // cover's bridge grant must not carry over; re-handshake under a
            // new episode id. No end event, so Dart's suppression never lapses.
            //
            // A hold that ends with the cover still up and no bridge re-handshakes
            // for the same reason: the enable was refused while replay was off (it
            // requires an active recording), so without this Dart keeps showing a
            // placeholder it emitted for an episode the SDK has since stopped
            // recording, and nothing replaces it until the cover goes away.
            let resumedUnbridged = resumedFromHold && !bridgeEnabled
            let coverSwapped = occluded && isOccluded && (notOccludedTicks > 0 || resumedUnbridged)
            notOccludedTicks = 0
            if occluded != isOccluded {
                isOccluded = occluded
                if occluded {
                    occlusionEpisode += 1
                } else {
                    bridgeEnabled = false
                    bridgeEpisodeStarted = false
                }
                bridgeFailureStrikes = 0
                pushOcclusionEvent(occluded: occluded)
            } else if coverSwapped {
                occlusionEpisode += 1
                bridgeEnabled = false
                bridgeEpisodeStarted = false
                bridgeFailureStrikes = 0
                pushOcclusionEvent(occluded: true)
            }
            if occluded, bridgeEnabled {
                // First capture of an episode settles the presentation with
                // afterScreenUpdates; steady-state ticks avoid it because it
                // visibly flickers secure text fields.
                let isFirst = !bridgeEpisodeStarted
                if PostHogSDK.shared.captureSessionReplaySnapshot(episodeFirstFrame: isFirst) {
                    bridgeEpisodeStarted = true
                    bridgeFailureStrikes = 0
                } else if !bridgeEpisodeStarted {
                    // Demotion is gated on the episode never having delivered:
                    // captures fail transiently during interaction (mid-transition
                    // skips), so demoting a working episode would swap real frames
                    // for the fallback. After first delivery, failures just hold
                    // the last good frame.
                    bridgeFailureStrikes += 1
                    if bridgeFailureStrikes >= Self.bridgeFailureStrikeLimit {
                        bridgeEnabled = false
                        pushOcclusionEvent(occluded: true, bridgeFailed: true)
                    }
                }
            }
        }

        /// Whether the Flutter surface is NOT what the user currently sees,
        /// evaluated live — no cached identities. Single windows pass per tick.
        private static func isFlutterOccluded() -> Bool {
            let windows = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
            guard let flutterWindow = windows.first(where: {
                containsFlutterViewController($0.rootViewController)
            }) else {
                // Fail open: without a Flutter window there is nothing to blank.
                return false
            }
            // Walk the whole presentation chain: native SDKs routinely present
            // full-screen from the top of an existing chain. A single geometric
            // + opacity test covers every presentation style: popovers, alerts,
            // and portrait sheets fail the coverage check; full-screen covers
            // (including compact-height sheets) pass it.
            var top = flutterWindow.rootViewController
            while let presented = top?.presentedViewController {
                if let view = presented.view,
                   Self.containsOpaqueCoveringView(view, window: flutterWindow)
                {
                    return true
                }
                top = presented
            }
            // An SDK-owned window made key above Flutter (e.g. Superwall
            // presents its paywall in its own UIWindow + makeKeyAndVisible).
            // It must actually cover the screen with opaque content —
            // floating-button, banner, or transparent passthrough windows that
            // hold key status do not count. Scoped to the Flutter window's
            // scene: on multi-scene (iPad) apps another scene's key window
            // does not cover this one.
            let sceneWindows = flutterWindow.windowScene?.windows ?? windows
            if let keyWindow = sceneWindows.first(where: \.isKeyWindow),
               keyWindow !== flutterWindow,
               !isSystemWindow(keyWindow),
               coversScreen(keyWindow),
               containsOpaqueCoveringView(keyWindow, window: keyWindow)
            {
                return true
            }
            return false
        }

        /// Whether [view]'s tree contains an opaque view that covers the
        /// window — a hierarchy test, because a single-view background check
        /// misses the common clear-container-with-opaque-child pattern of
        /// payment/auth SDKs. isOpaque is a rendering hint (defaults true), so
        /// only background-color alpha counts. Known bias: covers drawn purely
        /// by layers (camera previews) without an opaque background are missed
        /// and fall back to pre-feature stale-frame behavior.
        private static func containsOpaqueCoveringView(
            _ view: UIView,
            window: UIWindow,
            depth: Int = 0
        ) -> Bool {
            // Depth bound is a runaway guard, not a search budget — complex
            // SDK view trees nest far deeper than a handful of levels, and a
            // missed opaque cover silently disables the feature for that
            // screen. The walk early-exits on the first hit.
            guard depth <= 16, !view.isHidden, view.alpha >= 0.99 else {
                return false
            }
            let frameInWindow = view.convert(view.bounds, to: window)
            let windowArea = window.bounds.width * window.bounds.height
            guard windowArea > 0 else { return false }
            let covered = frameInWindow.intersection(window.bounds)
            let coversBounds = (covered.width * covered.height) >= windowArea * 0.95
            if coversBounds,
               let background = view.backgroundColor,
               background.cgColor.alpha >= 0.99
            {
                return true
            }
            // A child can cover even when its container is clear.
            return view.subviews.contains {
                containsOpaqueCoveringView($0, window: window, depth: depth + 1)
            }
        }
    #endif

    #if os(iOS)
        private static func containsFlutterViewController(_ viewController: UIViewController?) -> Bool {
            guard let viewController else {
                return false
            }
            if viewController is FlutterViewController {
                return true
            }
            return viewController.children.contains { $0 is FlutterViewController }
        }

        private static func isSystemWindow(_ window: UIWindow) -> Bool {
            let className = String(describing: type(of: window))
            return className.contains("Keyboard") || className.contains("TextEffects")
        }

        private static func coversScreen(_ window: UIWindow) -> Bool {
            guard !window.isHidden, window.alpha > 0.01 else { return false }
            let screen = window.screen.bounds.size
            guard screen.width > 0, screen.height > 0 else { return false }
            let size = window.frame.size
            return size.width >= screen.width * 0.95 && size.height >= screen.height * 0.95
        }
    #endif

    private func sendMetaEvent(_ call: FlutterMethodCall,
                               result: @escaping FlutterResult)
    {
        #if os(iOS)
            let date = Date()
            let timestamp = dateToMillis(date)
            if let args = call.arguments as? [String: Any] {
                let width = args["width"] as? Int ?? 0
                let height = args["height"] as? Int ?? 0
                let screen = args["screen"] as? String ?? ""

                if width == 0 || height == 0 {
                    _badArgumentError(result)
                    return
                }

                dispatchQueue.async {
                    var snapshotsData: [Any] = []
                    let data: [String: Any] = ["width": width, "height": height, "href": screen]

                    let snapshotData: [String: Any] = ["type": 4, "data": data, "timestamp": timestamp]
                    snapshotsData.append(snapshotData)

                    PostHogSDK.shared.capture("$snapshot", properties: ["$snapshot_source": "mobile", "$snapshot_data": snapshotsData], timestamp: date)
                }

                result(nil)
            } else {
                _badArgumentError(result)
            }
        #else
            result(nil)
        #endif
    }

    private func sendNetworkEvent(_ call: FlutterMethodCall,
                                  result: @escaping FlutterResult)
    {
        #if os(iOS)
            guard let args = call.arguments as? [String: Any],
                  let url = args["url"] as? String,
                  let method = args["method"] as? String,
                  let startMs = (args["startTimestampMs"] as? NSNumber)?.int64Value,
                  let durationMs = (args["durationMs"] as? NSNumber)?.int64Value
            else {
                _badArgumentError(result)
                return
            }

            let statusCode = (args["statusCode"] as? NSNumber)?.intValue
            let transferSize = (args["transferSize"] as? NSNumber)?.int64Value
            let requestHeaders = Self.stringDictionary(args["requestHeaders"])
            let responseHeaders = Self.stringDictionary(args["responseHeaders"])
            let requestBody = args["requestBody"] as? String
            let responseBody = args["responseBody"] as? String
            let startMirrorState = Self.parseStartMirrorState(args["startMirrorState"] as? String)
            let replayActivationGeneration = (args["replayActivationGeneration"] as? NSNumber)?.intValue
            let stopGeneration = (args["stopGeneration"] as? NSNumber)?.intValue
            let lifecycleGeneration = (args["lifecycleGeneration"] as? NSNumber)?.intValue
            let headersDisableGeneration = (args["headersDisableGeneration"] as? NSNumber)?.uint64Value
            let bodyDisableGeneration = (args["bodyDisableGeneration"] as? NSNumber)?.uint64Value
            let hasConfig = args["hasConfig"] as? Bool ?? true

            dispatchQueue.async {
                // Dart counts the bodies against its budget until the reply, so reply after the work.
                defer { DispatchQueue.main.async { result(nil) } }
                // Checked here and not on arrival, so a setup() that ran while the record was
                // queued applies. After a close(), the SDK rejects the older generations.
                guard hasConfig || !Self.restrictsNetworkRecords else { return }
                var request: [String: Any] = [
                    "name": url,
                    "method": method,
                    "timestamp": startMs,
                    "duration": durationMs,
                    "initiatorType": "fetch",
                    "entryType": "resource",
                ]
                if let statusCode {
                    request["responseStatus"] = statusCode
                }
                if let transferSize, transferSize > 0 {
                    request["transferSize"] = transferSize
                }
                if let requestHeaders {
                    request["requestHeaders"] = requestHeaders
                }
                if let responseHeaders {
                    request["responseHeaders"] = responseHeaders
                }
                if let requestBody {
                    request["requestBody"] = requestBody
                }
                if let responseBody {
                    request["responseBody"] = responseBody
                }

                // Before setup() this call can't record, but it reports an opted-out state
                // that makes Dart drop other requests in flight.
                guard !PostHogSDK.shared.getDistinctId().isEmpty else { return }
                let date = Date(timeIntervalSince1970: TimeInterval(startMs) / 1000)
                let capture: ([String: Any]) -> Bool = { request in
                    if let wrapperCapturer = self.wrapperNetworkRecordCapturer {
                        return wrapperCapturer(
                            request,
                            date,
                            startMirrorState,
                            replayActivationGeneration,
                            stopGeneration,
                            lifecycleGeneration,
                            headersDisableGeneration,
                            bodyDisableGeneration
                        )
                    }
                    return PostHogSDK.shared.captureWrapperReplayNetworkRecord(
                        request,
                        timestamp: date,
                        startMirrorState: startMirrorState,
                        startReplayActivationGeneration: replayActivationGeneration,
                        startStopGeneration: stopGeneration,
                        startLifecycleGeneration: lifecycleGeneration,
                        startHeadersDisableGeneration: headersDisableGeneration,
                        startBodyDisableGeneration: bodyDisableGeneration
                    )
                }
                guard !capture(request), requestBody != nil || responseBody != nil else { return }
                // The SDK sends nothing for a record whose bodies exceed its pending limit. The start
                // generations stay, so a record it rejected for a stop or reset is rejected again.
                request["requestBody"] = nil
                request["responseBody"] = nil
                _ = capture(request)
            }
        #else
            result(nil)
        #endif
    }

    #if os(iOS)
        private static func stringDictionary(_ value: Any?) -> [String: String]? {
            guard let raw = value as? [String: Any], !raw.isEmpty else {
                return nil
            }
            var filtered: [String: String] = [:]
            for (key, entry) in raw {
                if let stringValue = entry as? String {
                    filtered[key] = stringValue
                }
            }
            return filtered.isEmpty ? nil : filtered
        }

        private static func parseStartMirrorState(_ raw: String?) -> PostHogWrapperNetworkStartMirrorState {
            switch raw {
            case "active":
                return .active
            case "knownInactive", "known-inactive":
                return .knownInactive
            default:
                return .unknown
            }
        }
    #endif

    private func sendFullSnapshot(_ call: FlutterMethodCall,
                                  result: @escaping FlutterResult)
    {
        #if os(iOS)
            let date = Date()
            let timestamp = dateToMillis(date)
            if let args = call.arguments as? [String: Any] {
                let id = args["id"] as? Int ?? 1
                let x = args["x"] as? Int ?? 0
                let y = args["y"] as? Int ?? 0

                guard let imageBytes = args["imageBytes"] as? FlutterStandardTypedData else {
                    _badArgumentError(result)
                    return
                }

                dispatchQueue.async {
                    // Reply only once the frame is captured: Dart marks a frame
                    // delivered on success, and a delivered frame is not re-sent
                    // while the pixels stay the same.
                    guard let image = UIImage(data: imageBytes.data),
                          let base64 = imageToBase64(image)
                    else {
                        DispatchQueue.main.async {
                            result(FlutterError(code: "PosthogFlutterException",
                                                message: "Could not encode the replay snapshot",
                                                details: nil))
                        }
                        return
                    }

                    var snapshotsData: [Any] = []
                    var wireframes: [Any] = []

                    let wireframe: [String: Any] = [
                        "id": id,
                        "x": x,
                        "y": y,
                        "width": Int(image.size.width),
                        "height": Int(image.size.height),
                        "type": "screenshot",
                        "base64": base64,
                        "style": [:],
                    ]

                    wireframes.append(wireframe)
                    let initialOffset = ["top": 0, "left": 0]
                    let data: [String: Any] = ["initialOffset": initialOffset, "wireframes": wireframes]
                    let snapshotData: [String: Any] = ["type": 2, "data": data, "timestamp": timestamp]
                    snapshotsData.append(snapshotData)

                    PostHogSDK.shared.capture("$snapshot", properties: ["$snapshot_source": "mobile", "$snapshot_data": snapshotsData], timestamp: date)
                    DispatchQueue.main.async { result(nil) }
                }
            } else {
                _badArgumentError(result)
            }
        #else
            result(nil)
        #endif
    }

    private func isSessionReplayActive(result: @escaping FlutterResult) {
        #if os(iOS)
            result(PostHogSDK.shared.isSessionReplayActive())
        #else
            result(false)
        #endif
    }

    private func getSessionReplayState(result: @escaping FlutterResult) {
        #if os(iOS)
            // Neither read mutates session state: getSessionId() is hard-wired
            // readOnly: true, matching peekSessionId() on Android. Sending a frame still
            // applies expiry, but the SDK reads the session of a network record readOnly too.
            let captureState = sessionReplayNetworkCaptureStateProvider()
            var state = replayNetworkStateMap(captureState)
            if let sessionId = PostHogSDK.shared.getSessionId() {
                state["sessionId"] = sessionId
            }
            let masking = PostHogSDK.shared.sessionReplayResolvedMasking()
            if let maskAllTexts = masking["maskAllTextInputs"] {
                state["maskAllTexts"] = maskAllTexts
            }
            if let maskAllImages = masking["maskAllImages"] {
                state["maskAllImages"] = maskAllImages
            }
            result(state)
        #else
            result(["isActive": false])
        #endif
    }

    private func startSessionRecording(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        #if os(iOS)
            let resumeCurrent = call.arguments as? Bool ?? true
            PostHogSDK.shared.startSessionRecording(resumeCurrent: resumeCurrent)
            result(nil)
        #else
            result(nil)
        #endif
    }

    private func stopSessionRecording(result: @escaping FlutterResult) {
        #if os(iOS)
            PostHogSDK.shared.stopSessionRecording()
            result(nil)
        #else
            result(nil)
        #endif
    }

    private func openUrl(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let url = call.arguments as? String,
           let urlObject = URL(string: url)
        {
            #if os(iOS)
                if UIApplication.shared.canOpenURL(urlObject) {
                    UIApplication.shared.open(urlObject)
                }
            #else
                NSWorkspace.shared.open(urlObject)
            #endif
            result(nil)
        } else {
            result(FlutterError(code: "InvalidArguments",
                                message: "Invalid URL",
                                details: "The URL provided is invalid"))
        }
    }

    private func setup(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any] {
            builtEvents.removeAll()
            #if os(iOS)
                if args["restrictsNetworkRecords"] as? Bool == true {
                    Self.restrictsNetworkRecords = true
                }
            #endif
            PosthogFlutterPlugin.setupPostHog(args, anchor: self)
            #if os(iOS)
                if !PostHogSDK.shared.getDistinctId().isEmpty {
                    pushCurrentReplayNetworkState()
                }
                // Pushes are queued on main, so an inline reply can overtake them and
                // Dart's setup() would complete before it knows the replay state.
                DispatchQueue.main.async { result(nil) }
            #else
                result(nil)
            #endif
        } else {
            _badArgumentError(result)
        }
    }

    private func getFeatureFlag(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let featureFlagKey = args["key"] as? String
        {
            // A missing sendEvent follows config.sendFeatureFlagEvent.
            let value: Any?
            if let sendEvent = args["sendEvent"] as? Bool {
                value = PostHogSDK.shared.getFeatureFlag(featureFlagKey, sendFeatureFlagEvent: sendEvent)
            } else {
                value = PostHogSDK.shared.getFeatureFlag(featureFlagKey)
            }
            result(value)
        } else {
            _badArgumentError(result)
        }
    }

    private func isFeatureEnabled(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let featureFlagKey = args["key"] as? String
        {
            let value: Bool
            if let sendEvent = args["sendEvent"] as? Bool {
                value = PostHogSDK.shared.isFeatureEnabled(featureFlagKey, sendFeatureFlagEvent: sendEvent)
            } else {
                value = PostHogSDK.shared.isFeatureEnabled(featureFlagKey)
            }
            result(value)
        } else {
            _badArgumentError(result)
        }
    }

    private func getFeatureFlagResult(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let featureFlagKey = args["key"] as? String
        {
            // A missing sendEvent follows config.sendFeatureFlagEvent.
            let flagResult: PostHogFeatureFlagResult?
            if let sendEvent = args["sendEvent"] as? Bool {
                flagResult = PostHogSDK.shared.getFeatureFlagResult(featureFlagKey, sendFeatureFlagEvent: sendEvent)
            } else {
                flagResult = PostHogSDK.shared.getFeatureFlagResult(featureFlagKey)
            }

            if let flagResult {
                result([
                    "key": flagResult.key,
                    "enabled": flagResult.enabled,
                    "variant": flagResult.variant as Any,
                    "payload": flagResult.payload as Any,
                ])
            } else {
                result(nil)
            }
        } else {
            _badArgumentError(result)
        }
    }

    private func getAllFeatureFlags(_ result: @escaping FlutterResult) {
        let flagResults = PostHogSDK.shared.getAllFeatureFlags()?.map { flagResult -> [String: Any] in
            [
                "key": flagResult.key,
                "enabled": flagResult.enabled,
                "variant": flagResult.variant as Any,
                "payload": flagResult.payload as Any,
            ]
        }
        result(flagResults)
    }

    private func identify(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let userId = args["userId"] as? String
        {
            let userProperties = args["userProperties"] as? [String: Any]
            let userPropertiesSetOnce = args["userPropertiesSetOnce"] as? [String: Any]
            let options = args["options"] as? [String: Any]

            PostHogSDK.shared.identify(
                userId,
                userProperties: userProperties,
                userPropertiesSetOnce: userPropertiesSetOnce,
                options: options
            )
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func setPersonProperties(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any] {
            let userPropertiesToSet = args["userPropertiesToSet"] as? [String: Any]
            let userPropertiesToSetOnce = args["userPropertiesToSetOnce"] as? [String: Any]
            let options = args["options"] as? [String: Any]

            PostHogSDK.shared.setPersonProperties(
                userPropertiesToSet: userPropertiesToSet,
                userPropertiesToSetOnce: userPropertiesToSetOnce,
                options: options
            )
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func capture(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let eventName = args["eventName"] as? String
        {
            let properties = args["properties"] as? [String: Any]
            let userProperties = args["userProperties"] as? [String: Any]
            let userPropertiesSetOnce = args["userPropertiesSetOnce"] as? [String: Any]
            let options = args["options"] as? [String: Any]
            PostHogSDK.shared.capture(
                eventName,
                properties: properties,
                userProperties: userProperties,
                userPropertiesSetOnce: userPropertiesSetOnce,
                options: options
            )
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func captureAi(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let eventName = args["eventName"] as? String
        {
            let properties = args["properties"] as? [String: Any]
            let userProperties = args["userProperties"] as? [String: Any]
            let userPropertiesSetOnce = args["userPropertiesSetOnce"] as? [String: Any]
            let options = args["options"] as? [String: Any]
            let uuid = PostHogSDK.shared.captureAi(
                eventName,
                properties: properties,
                userProperties: userProperties,
                userPropertiesSetOnce: userPropertiesSetOnce,
                options: options
            )
            result(uuid)
        } else {
            _badArgumentError(result)
        }
    }

    private func screen(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let screenName = args["screenName"] as? String
        {
            let properties = args["properties"] as? [String: Any]
            let options = args["options"] as? [String: Any]
            PostHogSDK.shared.screen(
                screenName,
                properties: properties,
                options: options
            )
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    /// Builds the event a capture, screen or captureException call would send,
    /// for the Dart beforeSend callbacks, and returns it to Dart. Returns nil
    /// when the SDK skips it.
    private func buildEvent(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        guard let args = call.arguments as? [String: Any],
              let eventName = args["eventName"] as? String
        else {
            _badArgumentError(result)
            return
        }
        let timestamp = (args["timestamp"] as? Int64).map {
            Date(timeIntervalSince1970: TimeInterval($0) / 1000.0)
        }
        let built = PostHogSDK.shared.buildEventForWrapper(
            event: eventName,
            distinctId: nil,
            properties: args["properties"] as? [String: Any],
            userProperties: args["userProperties"] as? [String: Any],
            userPropertiesSetOnce: args["userPropertiesSetOnce"] as? [String: Any],
            groups: nil,
            options: args["options"] as? [String: Any],
            timestamp: timestamp,
            ai: args["ai"] as? Bool ?? false
        )
        guard let built else {
            result(nil)
            return
        }
        let uuid = built.uuid.uuidString.lowercased()
        let now = ProcessInfo.processInfo.systemUptime
        builtEvents = builtEvents.filter { now - $0.value.builtAt < Self.builtEventTimeout }
        builtEvents[uuid] = (built, now)
        result([
            "event": built.event,
            "uuid": uuid,
            "distinctId": built.distinctId,
            "timestamp": Int64((built.timestamp.timeIntervalSince1970 * 1000).rounded()),
            "properties": built.properties,
            "options": built.options,
        ])
    }

    /// Sends an event from `buildEvent` as the Dart beforeSend callbacks left
    /// it. Returns its uuid once queued, or nil.
    private func sendBuiltEvent(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        guard let args = call.arguments as? [String: Any],
              let uuid = args["uuid"] as? String,
              let eventName = args["event"] as? String
        else {
            _badArgumentError(result)
            return
        }
        guard let built = builtEvents.removeValue(forKey: uuid)?.event else {
            result(nil)
            return
        }
        built.event = eventName
        built.properties = args["properties"] as? [String: Any] ?? [:]
        built.options = args["options"] as? [String: Any] ?? [:]
        if let distinctId = args["distinctId"] as? String,
           !distinctId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            built.distinctId = distinctId
        }
        if let timestampMs = args["timestamp"] as? Int64 {
            built.timestamp = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1000.0)
        }
        result(PostHogSDK.shared.sendBuiltEventForWrapper(built, ai: args["ai"] as? Bool ?? false))
    }

    /// Drops an event from `buildEvent` that a Dart beforeSend callback dropped.
    private func discardBuiltEvent(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let uuid = (call.arguments as? [String: Any])?["uuid"] as? String {
            builtEvents.removeValue(forKey: uuid)
        }
        result(nil)
    }

    private func captureLog(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let body = args["body"] as? String
        {
            let level = args["level"] as? String ?? "info"
            let attributes = args["attributes"] as? [String: Any]
            let traceId = args["traceId"] as? String
            let spanId = args["spanId"] as? String
            // traceFlags 0 is meaningful (W3C sampled-false); nil omits it.
            let traceFlags = args["traceFlags"] as? Int
            // PostHogLogSeverity.from(name:) is internal in the SDK, so map the
            // wire string here. Unknown levels fall back to .info.
            let severity = severityFromString(level)
            PostHogSDK.shared.captureLog(
                body,
                level: severity,
                attributes: attributes,
                traceId: traceId,
                spanId: spanId,
                traceFlags: traceFlags
            )
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    // Maps the wire level to PostHogLogSeverity using only public enum cases
    // (the SDK's `from(name:)` is internal). Unknown levels fall back to .info.
    private func severityFromString(_ level: String) -> PostHogLogSeverity {
        switch level.lowercased() {
        case "trace": return .trace
        case "debug": return .debug
        case "info": return .info
        case "warn": return .warn
        case "error": return .error
        case "fatal": return .fatal
        default: return .info
        }
    }

    private func alias(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let alias = args["alias"] as? String
        {
            let options = args["options"] as? [String: Any]
            PostHogSDK.shared.alias(alias, options: options)
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func captureFeatureView(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let flag = args["flag"] as? String
        {
            PostHogSDK.shared.captureFeatureView(flag: flag, flagVariant: args["flagVariant"] as? String)
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func captureFeatureInteraction(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let flag = args["flag"] as? String
        {
            PostHogSDK.shared.captureFeatureInteraction(flag: flag, flagVariant: args["flagVariant"] as? String)
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func distinctId(_ result: @escaping FlutterResult) {
        let val = PostHogSDK.shared.getDistinctId()
        result(val)
    }

    private func reset(_ result: @escaping FlutterResult) {
        PostHogSDK.shared.reset()
        result(nil)
    }

    private func enable(_ result: @escaping FlutterResult) {
        PostHogSDK.shared.optIn()
        result(nil)
    }

    private func disable(_ result: @escaping FlutterResult) {
        PostHogSDK.shared.optOut()
        result(nil)
    }

    private func isOptOut(_ result: @escaping FlutterResult) {
        let isOptedOut = PostHogSDK.shared.isOptOut()
        result(isOptedOut)
    }

    private func debug(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let debug = args["debug"] as? Bool
        {
            PostHogSDK.shared.debug(debug)
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func reloadFeatureFlags(_ result: @escaping FlutterResult) {
        // Resolve the Dart Future only once flags have actually finished loading.
        // The native callback fires on a background thread, so hop to main for Flutter.
        PostHogSDK.shared.reloadFeatureFlags { loaded in
            DispatchQueue.main.async {
                result(Self.featureFlagsLoadedMap(loaded))
            }
        }
    }

    // reloadFeatureFlags is handled on the Dart side (so the Future resolves only
    // after the awaited reload completes), so we always disable the native reload.
    private func setPersonPropertiesForFlags(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let userProperties = args["userProperties"] as? [String: Any]
        {
            PostHogSDK.shared.setPersonPropertiesForFlags(userProperties, reloadFeatureFlags: false)
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func resetPersonPropertiesForFlags(_ result: @escaping FlutterResult) {
        PostHogSDK.shared.resetPersonPropertiesForFlags(reloadFeatureFlags: false)
        result(nil)
    }

    private func setGroupPropertiesForFlags(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let groupType = args["groupType"] as? String,
           let groupProperties = args["groupProperties"] as? [String: Any]
        {
            PostHogSDK.shared.setGroupPropertiesForFlags(groupType, properties: groupProperties, reloadFeatureFlags: false)
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func resetGroupPropertiesForFlags(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        let groupType = (call.arguments as? [String: Any])?["groupType"] as? String
        if let groupType = groupType {
            PostHogSDK.shared.resetGroupPropertiesForFlags(groupType, reloadFeatureFlags: false)
        } else {
            PostHogSDK.shared.resetGroupPropertiesForFlags(reloadFeatureFlags: false)
        }
        result(nil)
    }

    private func group(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let groupType = args["groupType"] as? String,
           let groupKey = args["groupKey"] as? String
        {
            let groupProperties = args["groupProperties"] as? [String: Any]
            let options = args["options"] as? [String: Any]
            PostHogSDK.shared.group(type: groupType, key: groupKey, groupProperties: groupProperties, options: options)
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func register(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let key = args["key"] as? String,
           let value = args["value"]
        {
            PostHogSDK.shared.register([key: value])
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func unregister(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let key = args["key"] as? String
        {
            PostHogSDK.shared.unregister(key)
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func registerOptions(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let options = args["options"] as? [String: Any]
        {
            PostHogSDK.shared.registerOptionsForWrapper(options)
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func unregisterOptions(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        if let args = call.arguments as? [String: Any],
           let key = args["key"] as? String
        {
            PostHogSDK.shared.unregisterOptionsForWrapper(key)
            result(nil)
        } else {
            _badArgumentError(result)
        }
    }

    private func flush(_ result: @escaping FlutterResult) {
        PostHogSDK.shared.flush()
        result(nil)
    }

    private func registerPushNotificationToken(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        #if os(iOS)
            if let args = call.arguments as? [String: Any],
               let deviceToken = args["deviceToken"] as? String,
               // A blank token is dropped silently by the native SDK, so surface
               // it here like the missing case instead of reporting false success.
               !deviceToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                // Match the Android bridge: a blank appId means "not provided", so the
                // native SDK falls back to the bundle id instead of silently no-oping.
                let trimmedAppId = (args["appId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let appId = (trimmedAppId?.isEmpty ?? true) ? nil : trimmedAppId
                PostHogSDK.shared.registerPushNotificationToken(deviceToken, appId: appId)
                result(nil)
            } else {
                _badArgumentError(result)
            }
        #else
            result(nil)
        #endif
    }

    private func unregisterPushNotificationToken(_ result: @escaping FlutterResult) {
        #if os(iOS)
            PostHogSDK.shared.unregisterPushNotificationToken()
            result(nil)
        #else
            result(nil)
        #endif
    }

    private func capturePushNotificationOpened(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        #if os(iOS) || os(macOS)
            guard let args = call.arguments as? [String: Any] else {
                _badArgumentError(result)
                return
            }
            PostHogSDK.shared.capturePushNotificationOpened(
                title: args["title"] as? String,
                subtitle: args["subtitle"] as? String,
                body: args["body"] as? String,
                payload: args["payload"] as? [String: Any],
                action: args["action"] as? String
            )
            result(nil)
        #else
            result(nil)
        #endif
    }

    private func captureException(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let arguments = call.arguments as? [String: Any] else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Invalid arguments for captureException", details: nil))
            return
        }

        let properties = arguments["properties"] as? [String: Any]
        let options = arguments["options"] as? [String: Any]

        // Extract timestamp from Flutter and convert to Date
        var timestamp: Date? = nil
        if let timestampMs = arguments["timestamp"] as? Int64 {
            timestamp = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1000.0)
        }

        // Use capture method with timestamp to ensure Flutter timestamp is used
        PostHogSDK.shared.capture("$exception", properties: properties, timestamp: timestamp, options: options)
        result(nil)
    }

    private func addExceptionStep(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let arguments = call.arguments as? [String: Any],
              let message = arguments["message"] as? String
        else {
            _badArgumentError(result)
            return
        }

        let properties = arguments["properties"] as? [String: Any]
        PostHogSDK.shared.addExceptionStep(message, properties: properties)
        result(nil)
    }

    private func close(_ result: @escaping FlutterResult) {
        builtEvents.removeAll()
        PostHogSDK.shared.close()
        #if os(iOS)
            Self.restrictsNetworkRecords = false
        #endif
        result(nil)
    }

    private func getSessionId(result: @escaping FlutterResult) {
        result(PostHogSDK.shared.getSessionId())
    }

    private func getTracingIds(result: @escaping FlutterResult) {
        var ids: [String: Any] = [
            "distinctId": PostHogSDK.shared.getDistinctId(),
            "optedOut": PostHogSDK.shared.isOptOut(),
        ]
        if let sessionId = PostHogSDK.shared.getSessionId() {
            ids["sessionId"] = sessionId
        }
        result(ids)
    }

    // Return bad Arguments error
    private func _badArgumentError(_ result: @escaping FlutterResult) {
        result(FlutterError(
            code: "PosthogFlutterException", message: "Missing arguments!", details: nil
        ))
    }

    private func invokeFlutterMethod(_ method: String, arguments: Any? = nil) {
        DispatchQueue.main.async { [weak self] in
            self?.channel?.invokeMethod(method, arguments: arguments)
        }
    }
}
