import Flutter
@_spi(PostHogInternal) import PostHog
@testable import posthog_flutter
import UIKit
import XCTest

// Unit tests of the Swift portion of this plugin's implementation.
//
// Mirrors the Android `PosthogFlutterPluginTest`. Run from the example app's
// iOS test target.
//
// See https://developer.apple.com/documentation/xctest for more information
// about using XCTest.

class RunnerTests: XCTestCase {
    func testCaptureLogRoutesToCaptureLogAndSucceeds() {
        var records: [PostHogLogRecord] = []
        let config = PostHogConfig(projectToken: "log-channel-test", host: "http://127.0.0.1:1")
        config.preloadFeatureFlags = false
        config.captureApplicationLifecycleEvents = false
        config.setBeforeSend { _ in nil }
        config.logs.setBeforeSend { record in
            records.append(record)
            return nil
        }
        PostHogSDK.shared.close()
        PostHogSDK.shared.setup(config)
        defer { PostHogSDK.shared.close() }
        let plugin = PosthogFlutterPlugin()

        let arguments: [String: Any] = [
            "body": "checkout completed",
            "level": "warn",
            "attributes": ["order_id": "ord_789"],
            "traceId": "4bf92f3577b34da6a3ce929d0e0e4736",
            "spanId": "00f067aa0ba902b7",
            "traceFlags": 1,
        ]
        let call = FlutterMethodCall(methodName: "captureLog", arguments: arguments)

        var resultCalled = false
        var resultValue: Any?
        plugin.handle(call) { value in
            resultCalled = true
            resultValue = value
        }

        XCTAssertTrue(resultCalled)
        XCTAssertNil(resultValue)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.body, "checkout completed")
        XCTAssertEqual(records.first?.level, .warn)
        XCTAssertEqual(records.first?.attributes["order_id"] as? String, "ord_789")
        XCTAssertEqual(records.first?.traceId, "4bf92f3577b34da6a3ce929d0e0e4736")
        XCTAssertEqual(records.first?.spanId, "00f067aa0ba902b7")
        XCTAssertEqual(records.first?.traceFlags, 1)

        plugin.handle(FlutterMethodCall(methodName: "captureLog", arguments: ["body": "default", "traceFlags": 0])) { _ in }
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.last?.body, "default")
        XCTAssertEqual(records.last?.level, .info)
        XCTAssertEqual(records.last?.traceFlags, 0)
        XCTAssertNil(records.last?.traceId)
        XCTAssertNil(records.last?.spanId)
    }

    func testFlutterVersionAddedOnlyToInstallAndUpdateEvents() throws {
        var flutterVersions: [String: String] = [:]
        let config = PostHogConfig(projectToken: "flutter-version-test", host: "http://127.0.0.1:1")
        config.preloadFeatureFlags = false
        config.captureApplicationLifecycleEvents = false
        config.setBeforeSend(
            try XCTUnwrap(PosthogFlutterPlugin.flutterVersionBeforeSend(["flutterVersion": "3.35.0"])),
            { event in
                flutterVersions[event.event] = event.properties["$flutter_version"] as? String ?? "none"
                return nil
            }
        )
        PostHogSDK.shared.close()
        PostHogSDK.shared.setup(config)
        defer { PostHogSDK.shared.close() }

        for event in ["Application Installed", "Application Updated", "Application Opened", "custom"] {
            PostHogSDK.shared.capture(event)
        }

        XCTAssertEqual(flutterVersions, [
            "Application Installed": "3.35.0",
            "Application Updated": "3.35.0",
            "Application Opened": "none",
            "custom": "none",
        ])
        XCTAssertNil(PosthogFlutterPlugin.flutterVersionBeforeSend([:]))
    }

    func testSetupBeforeRegistrationSetsUpNativeSdk() {
        let registered = PosthogFlutterPlugin.instance
        PosthogFlutterPlugin.instance = nil
        PostHogSDK.shared.close()
        defer {
            PostHogSDK.shared.close()
            PosthogFlutterPlugin.instance = registered
        }

        PosthogFlutterPlugin.setupPostHog([
            "projectToken": "pre-registration-test",
            "host": "http://127.0.0.1:1",
            "preloadFeatureFlags": false,
            "captureApplicationLifecycleEvents": false,
        ])

        XCTAssertFalse(PostHogSDK.shared.getDistinctId().isEmpty)
    }

    func testGetTracingIdsAnswersDistinctIdAndSessionId() throws {
        let config = PostHogConfig(projectToken: "tracing-ids-test", host: "http://127.0.0.1:1")
        config.preloadFeatureFlags = false
        config.captureApplicationLifecycleEvents = false
        config.setBeforeSend { _ in nil }
        PostHogSDK.shared.close()
        PostHogSDK.shared.setup(config)
        defer { PostHogSDK.shared.close() }
        PostHogSDK.shared.identify("user-1")
        let plugin = PosthogFlutterPlugin()

        PostHogSDK.shared.startSession()
        let sessionId = try XCTUnwrap(PostHogSDK.shared.getSessionId())
        XCTAssertEqual(
            tracingIds(plugin) as NSDictionary,
            ["distinctId": "user-1", "sessionId": sessionId, "optedOut": false]
        )

        PostHogSDK.shared.endSession()
        XCTAssertEqual(tracingIds(plugin) as NSDictionary, ["distinctId": "user-1", "optedOut": false])
    }

    func testSetupWithReplayOffStartsOcclusionDetectorWhenCaptureNativeScreensIsTrue() {
        let plugin = PosthogFlutterPlugin()
        PostHogSDK.shared.close()
        defer {
            drainMainQueue()
            plugin.stopOcclusionDetector()
            PostHogSDK.shared.close()
        }

        PosthogFlutterPlugin.setupPostHog([
            "projectToken": "occlusion-setup-test",
            "host": "http://127.0.0.1:1",
            "sessionReplay": false,
            "preloadFeatureFlags": false,
            "captureApplicationLifecycleEvents": false,
            "sessionReplayConfig": ["captureNativeScreens": true],
        ], anchor: plugin)
        drainMainQueue()

        XCTAssertNotNil(plugin.occlusionTimer)
    }

    func testSetupWithCaptureNativeScreensOffLeavesOcclusionDetectorStopped() {
        let plugin = PosthogFlutterPlugin()
        PostHogSDK.shared.close()
        defer {
            drainMainQueue()
            plugin.stopOcclusionDetector()
            PostHogSDK.shared.close()
        }

        PosthogFlutterPlugin.setupPostHog([
            "projectToken": "occlusion-setup-test",
            "host": "http://127.0.0.1:1",
            "sessionReplay": true,
            "preloadFeatureFlags": false,
            "captureApplicationLifecycleEvents": false,
            "sessionReplayConfig": ["captureNativeScreens": false],
        ], anchor: plugin)
        drainMainQueue()

        XCTAssertNil(plugin.occlusionTimer)
    }

    func testCaptureLogMissingBodyReturnsError() {
        let plugin = PosthogFlutterPlugin()

        let call = FlutterMethodCall(methodName: "captureLog", arguments: [String: Any]())

        var resultValue: Any?
        plugin.handle(call) { value in
            resultValue = value
        }

        let error = resultValue as? FlutterError
        XCTAssertNotNil(error)
        XCTAssertEqual(error?.code, "PosthogFlutterException")
    }

    func testSendFullSnapshotReportsUndecodableImageAsError() {
        let reply = sendFullSnapshot(Data([0x00, 0x01, 0x02]))

        let error = reply as? FlutterError
        XCTAssertNotNil(error)
        XCTAssertEqual(error?.code, "PosthogFlutterException")
    }

    func testSendFullSnapshotSucceedsForDecodableImage() {
        let png = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }

        XCTAssertNil(sendFullSnapshot(png))
    }

    func testSendNetworkEventWithMissingOrInvalidArgumentsReturnsErrorAndCapturesNothing() {
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        let invalidArguments: [Any?] = [
            nil,
            ["url": "https://x.test/a"],
            ["url": "https://x.test/a", "method": "GET", "startTimestampMs": 1000],
            ["url": "https://x.test/a", "method": "GET", "startTimestampMs": "1000", "durationMs": 250],
            ["url": 1, "method": "GET", "startTimestampMs": 1000, "durationMs": 250],
        ]

        for arguments in invalidArguments {
            let (requests, reply) = sendNetworkEvent(arguments)
            let error = reply as? FlutterError
            XCTAssertNotNil(error, "arguments: \(String(describing: arguments))")
            XCTAssertEqual(error?.code, "PosthogFlutterException")
            XCTAssertTrue(requests.isEmpty)
        }
    }

    func testSendNetworkEventSendsTheTimingFields() throws {
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        let (requests, reply) = sendNetworkEvent(networkArguments())

        XCTAssertNil(reply)
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request["name"] as? String, "https://x.test/a?b=1")
        XCTAssertEqual(request["method"] as? String, "POST")
        XCTAssertEqual(request["timestamp"] as? Int64, 1_700_000_000_000)
        XCTAssertEqual(request["duration"] as? Int64, 250)
        XCTAssertEqual(request["responseStatus"] as? Int, 201)
        XCTAssertEqual(request["transferSize"] as? Int64, 512)
        XCTAssertEqual(request["initiatorType"] as? String, "fetch")
        XCTAssertEqual(request["entryType"] as? String, "resource")
    }

    func testSendNetworkEventOmitsAbsentStatusCodeAndZeroTransferSize() throws {
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        var arguments = networkArguments()
        arguments["statusCode"] = nil
        arguments["transferSize"] = 0
        let (requests, reply) = sendNetworkEvent(arguments)

        XCTAssertNil(reply)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request["name"] as? String, "https://x.test/a?b=1")
        XCTAssertNil(request["responseStatus"])
        XCTAssertNil(request["transferSize"])
    }

    func testSendNetworkEventBeforeSetupNeverReachesTheSdk() {
        PostHogSDK.shared.close()
        let plugin = PosthogFlutterPlugin()
        var captured = false
        plugin.wrapperNetworkRecordCapturer = { _, _, _, _, _, _, _, _ in
            captured = true
            return true
        }

        XCTAssertNil(networkEventReply(from: plugin, networkArguments()))

        XCTAssertFalse(captured)
    }

    func testSendNetworkEventAttachesHeadersAndBodiesAndOmitsEmptyOrAbsentValues() throws {
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        var withPayloads = networkArguments()
        withPayloads["requestHeaders"] = ["content-type": "application/json", "ignored-non-string": 42]
        withPayloads["responseHeaders"] = ["x-trace-id": "abc"]
        withPayloads["requestBody"] = #"{"ok":true}"#
        withPayloads["responseBody"] = ""
        let (requests1, reply1) = sendNetworkEvent(withPayloads)

        XCTAssertNil(reply1)
        let req1 = try XCTUnwrap(requests1.first)
        XCTAssertEqual(req1["requestHeaders"] as? [String: String], ["content-type": "application/json"])
        XCTAssertEqual(req1["responseHeaders"] as? [String: String], ["x-trace-id": "abc"])
        XCTAssertEqual(req1["requestBody"] as? String, #"{"ok":true}"#)
        XCTAssertEqual(req1["responseBody"] as? String, "")

        var withoutPayloads = networkArguments()
        withoutPayloads["requestHeaders"] = [String: Any]()
        withoutPayloads["responseHeaders"] = ["non-string": 123]
        withoutPayloads["requestBody"] = NSNull()
        let (requests2, reply2) = sendNetworkEvent(withoutPayloads)

        XCTAssertNil(reply2)
        let req2 = try XCTUnwrap(requests2.first)
        XCTAssertNil(req2["requestHeaders"])
        XCTAssertNil(req2["responseHeaders"])
        XCTAssertNil(req2["requestBody"])
        XCTAssertNil(req2["responseBody"])
    }

    func testSendNetworkEventParsesMirrorStateAndGenerationsForWrapperCapturer() throws {
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        struct RecordedCall {
            let request: [String: Any]
            let timestamp: Date
            let mirrorState: PostHogWrapperNetworkStartMirrorState
            let replayActivationGeneration: Int?
            let stopGeneration: Int?
            let lifecycleGeneration: Int?
        }

        let cases: [(raw: Any?, expected: PostHogWrapperNetworkStartMirrorState)] = [
            (nil, .unknown),
            ("unknown", .unknown),
            ("unexpected", .unknown),
            ("knownInactive", .knownInactive),
            ("known-inactive", .knownInactive),
            ("active", .active),
        ]

        for testCase in cases {
            var recorded: RecordedCall?
            let plugin = PosthogFlutterPlugin()
            plugin.wrapperNetworkRecordCapturer = { request, timestamp, mirrorState, actGen, stopGen, lifecycleGen, _, _ in
                recorded = RecordedCall(
                    request: request,
                    timestamp: timestamp,
                    mirrorState: mirrorState,
                    replayActivationGeneration: actGen,
                    stopGeneration: stopGen,
                    lifecycleGeneration: lifecycleGen
                )
                return true
            }

            var arguments = networkArguments()
            if let raw = testCase.raw {
                arguments["startMirrorState"] = raw
            }
            arguments["replayActivationGeneration"] = 4
            arguments["stopGeneration"] = 2
            arguments["lifecycleGeneration"] = 7
            arguments["requestHeaders"] = ["x-test": "1"]
            arguments["responseBody"] = "ok"

            XCTAssertNil(networkEventReply(from: plugin, arguments))
            let call = try XCTUnwrap(recorded)
            XCTAssertEqual(call.mirrorState, testCase.expected)
            XCTAssertEqual(call.replayActivationGeneration, 4)
            XCTAssertEqual(call.stopGeneration, 2)
            XCTAssertEqual(call.lifecycleGeneration, 7)
            XCTAssertEqual(call.timestamp, Date(timeIntervalSince1970: 1_700_000_000))
            XCTAssertEqual(call.request["requestHeaders"] as? [String: String], ["x-test": "1"])
            XCTAssertEqual(call.request["responseBody"] as? String, "ok")
        }
    }

    func testPayloadDisableGenerationsTravelFromStateMapToWrapperCapturer() throws {
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        let plugin = PosthogFlutterPlugin()
        plugin.sessionReplayNetworkCaptureStateProvider = {
            PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true,
                headersDisableGeneration: 6,
                bodyDisableGeneration: 9
            )
        }
        var recorded: [(headers: UInt64?, body: UInt64?)] = []
        plugin.wrapperNetworkRecordCapturer = { _, _, _, _, _, _, headersGen, bodyGen in
            recorded.append((headers: headersGen, body: bodyGen))
            return true
        }

        let state = sessionReplayState(plugin)
        var arguments = networkArguments()
        arguments["startMirrorState"] = "active"
        arguments["headersDisableGeneration"] = try XCTUnwrap(state["headersDisableGeneration"])
        arguments["bodyDisableGeneration"] = try XCTUnwrap(state["bodyDisableGeneration"])
        let encoded = FlutterStandardMethodCodec.sharedInstance().encode(
            FlutterMethodCall(methodName: "sendNetworkEvent", arguments: arguments)
        )
        plugin.handle(FlutterStandardMethodCodec.sharedInstance().decodeMethodCall(encoded)) { _ in }
        plugin.handle(FlutterMethodCall(methodName: "sendNetworkEvent", arguments: networkArguments())) { _ in }
        plugin.drainDispatchQueueForTesting()

        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded.first?.headers, 6)
        XCTAssertEqual(recorded.first?.body, 9)
        XCTAssertNil(recorded.last?.headers)
        XCTAssertNil(recorded.last?.body)
    }

    func testGetSessionReplayStateIncludesNetworkCaptureStateAndOptedOut() {
        _ = startCapturingSnapshots()
        defer {
            PostHogSDK.shared.optIn()
            PostHogSDK.shared.close()
        }

        let plugin = PosthogFlutterPlugin()
        var stubbedOptedOut = true
        plugin.sessionReplayNetworkCaptureStateProvider = {
            PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: stubbedOptedOut,
                explicitlyStopped: true,
                replayActivationGeneration: 3,
                stopGeneration: 2,
                lifecycleGeneration: 5,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: false
            )
        }

        XCTAssertFalse(PostHogSDK.shared.isOptOut())
        var state = sessionReplayState(plugin)
        XCTAssertEqual(state["isActive"] as? Bool, true)
        XCTAssertEqual(state["remoteNetworkTiming"] as? Bool, true)
        XCTAssertEqual(state["remoteNetworkHeaders"] as? Bool, true)
        XCTAssertEqual(state["remoteNetworkBodies"] as? Bool, false)
        XCTAssertEqual(state["explicitlyStopped"] as? Bool, true)
        XCTAssertEqual(state["replayActivationGeneration"] as? Int, 3)
        XCTAssertEqual(state["stopGeneration"] as? Int, 2)
        XCTAssertEqual(state["lifecycleGeneration"] as? Int, 5)
        XCTAssertEqual(state["optedOut"] as? Bool, true)

        PostHogSDK.shared.optOut()
        XCTAssertTrue(PostHogSDK.shared.isOptOut())
        stubbedOptedOut = false
        state = sessionReplayState(plugin)
        XCTAssertEqual(state["optedOut"] as? Bool, false)
    }

    func testGetSessionReplayStateFollowsDisableAndEnableWithoutStubbedProvider() {
        PostHogSDK.shared.close()
        let plugin = PosthogFlutterPlugin()
        XCTAssertEqual(sessionReplayState(plugin)["optedOut"] as? Bool, true)

        _ = startCapturingSnapshots()
        defer {
            PostHogSDK.shared.optIn()
            PostHogSDK.shared.close()
        }
        XCTAssertEqual(sessionReplayState(plugin)["optedOut"] as? Bool, false)

        plugin.handle(FlutterMethodCall(methodName: "disable", arguments: nil)) { _ in }
        XCTAssertEqual(sessionReplayState(plugin)["optedOut"] as? Bool, true)

        plugin.handle(FlutterMethodCall(methodName: "enable", arguments: nil)) { _ in }
        XCTAssertEqual(sessionReplayState(plugin)["optedOut"] as? Bool, false)

        PostHogSDK.shared.close()
        XCTAssertEqual(sessionReplayState(plugin)["optedOut"] as? Bool, true)
    }

    func testDetachFromEngineUnsubscribesReplayNetworkStateListener() throws {
        let previousInstance = PosthogFlutterPlugin.instance
        let config = PostHogConfig(projectToken: "detach-replay-state-test", host: "http://127.0.0.1:1")
        config.preloadFeatureFlags = false
        config.captureApplicationLifecycleEvents = false
        config.sessionReplay = true
        config.setBeforeSend { _ in nil }
        PostHogSDK.shared.close()
        PostHogSDK.shared.setup(config)
        defer {
            PostHogSDK.shared.close()
            PosthogFlutterPlugin.instance = previousInstance
        }

        let engine = FlutterEngine(name: "posthog-detach-test")
        let baseRegistrar = try XCTUnwrap(engine.registrar(forPlugin: "PosthogFlutterPlugin"))
        let messenger = SpyBinaryMessenger()
        let registrar = SpyPluginRegistrar(baseRegistrar: baseRegistrar, messenger: messenger)

        PosthogFlutterPlugin.register(with: registrar)
        let plugin = try XCTUnwrap(PosthogFlutterPlugin.instance)
        XCTAssertTrue(registrar.publishedValue === plugin)

        let beforeDetach = expectation(description: "replay state pushed before detach")
        beforeDetach.assertForOverFulfill = false
        messenger.onMethodCall = { channel, call in
            if channel == "posthog_flutter/replay_state", call.method == "onSessionReplayStateChanged",
               (call.arguments as? [String: Any])?["explicitlyStopped"] as? Bool == true
            {
                beforeDetach.fulfill()
            }
        }
        PostHogSDK.shared.stopSessionRecording()
        wait(for: [beforeDetach], timeout: 5)
        let countBeforeDetach = messenger.replayStateCalls.count
        XCTAssertGreaterThan(countBeforeDetach, 0)

        plugin.detachFromEngine(for: registrar)
        XCTAssertNil(PosthogFlutterPlugin.instance)

        PostHogSDK.shared.startSessionRecording(resumeCurrent: true)
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async {
            drained.fulfill()
        }
        wait(for: [drained], timeout: 5)

        let countAfterDetach = messenger.replayStateCalls.count
        XCTAssertEqual(countAfterDetach, countBeforeDetach)
    }

    func testReplayStatePushAfterFlagsLoadStaysOffTheFlagsChannel() throws {
        let previousInstance = PosthogFlutterPlugin.instance
        let config = PostHogConfig(projectToken: "replay-state-channel-test", host: "http://127.0.0.1:1")
        config.preloadFeatureFlags = false
        config.captureApplicationLifecycleEvents = false
        config.sessionReplay = true
        config.bootstrap = PostHogBootstrapConfig(featureFlags: ["early-flag": true], featureFlagPayloads: nil)
        config.setBeforeSend { _ in nil }
        PostHogSDK.shared.close()
        PostHogSDK.shared.setup(config)
        defer {
            PostHogSDK.shared.close()
            PosthogFlutterPlugin.instance = previousInstance
        }

        let engine = FlutterEngine(name: "posthog-replay-state-channel-test")
        let baseRegistrar = try XCTUnwrap(engine.registrar(forPlugin: "PosthogFlutterPlugin"))
        let messenger = SpyBinaryMessenger()
        let flagsSent = expectation(description: "flags load sent")
        flagsSent.assertForOverFulfill = false
        let stopSent = expectation(description: "stopped replay state sent")
        stopSent.assertForOverFulfill = false
        messenger.onMethodCall = { _, call in
            if call.method == "onFeatureFlagsCallback" {
                flagsSent.fulfill()
            } else if (call.arguments as? [String: Any])?["explicitlyStopped"] as? Bool == true {
                stopSent.fulfill()
            }
        }
        let registrar = SpyPluginRegistrar(baseRegistrar: baseRegistrar, messenger: messenger)
        PosthogFlutterPlugin.register(with: registrar)
        defer { PosthogFlutterPlugin.instance?.detachFromEngine(for: registrar) }
        wait(for: [flagsSent], timeout: 5)

        PostHogSDK.shared.stopSessionRecording()
        wait(for: [stopSent], timeout: 5)

        XCTAssertEqual(messenger.replayStateCalls.last.flatMap { ($0.arguments as? [String: Any])?["explicitlyStopped"] as? Bool }, true)
        XCTAssertEqual(Set(messenger.calls(on: "posthog_flutter").map(\.method)), ["onFeatureFlagsCallback"])
    }

    func testSetupRepliesAfterItsReplayStatePush() throws {
        let previousInstance = PosthogFlutterPlugin.instance
        PostHogSDK.shared.close()
        let engine = FlutterEngine(name: "posthog-setup-order-test")
        let baseRegistrar = try XCTUnwrap(engine.registrar(forPlugin: "PosthogFlutterPlugin"))
        let messenger = SpyBinaryMessenger()
        let registrar = SpyPluginRegistrar(baseRegistrar: baseRegistrar, messenger: messenger)
        PosthogFlutterPlugin.register(with: registrar)
        let plugin = try XCTUnwrap(PosthogFlutterPlugin.instance)
        defer {
            plugin.detachFromEngine(for: registrar)
            PostHogSDK.shared.close()
            PosthogFlutterPlugin.instance = previousInstance
        }
        let arguments: [String: Any] = [
            "projectToken": "setup-order-test",
            "host": "http://127.0.0.1:1",
            "preloadFeatureFlags": false,
            "captureApplicationLifecycleEvents": false,
            "sessionReplay": true,
        ]

        // The second setup() is ignored natively but still pushes the state.
        for attempt in 1 ... 2 {
            let pushedBefore = messenger.replayStateCalls.count
            var pushedAtReply: Int?
            let replied = expectation(description: "setup \(attempt) replied")
            plugin.handle(FlutterMethodCall(methodName: "setup", arguments: arguments)) { _ in
                pushedAtReply = messenger.replayStateCalls.count
                replied.fulfill()
            }
            wait(for: [replied], timeout: 5)
            XCTAssertGreaterThan(try XCTUnwrap(pushedAtReply), pushedBefore, "setup \(attempt)")
        }

        // A state that changes before the push is sent must not be overwritten by an older one.
        var remoteHeaders = false
        plugin.sessionReplayNetworkCaptureStateProvider = {
            PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: false,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 1,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: remoteHeaders,
                remoteRecordBody: false
            )
        }
        var headersAtReply: Bool?
        let replied = expectation(description: "setup with a changed state replied")
        plugin.handle(FlutterMethodCall(methodName: "setup", arguments: arguments)) { _ in
            headersAtReply = (messenger.replayStateCalls.last?.arguments as? [String: Any])?["remoteNetworkHeaders"] as? Bool
            replied.fulfill()
        }
        remoteHeaders = true
        wait(for: [replied], timeout: 5)
        XCTAssertEqual(headersAtReply, true)
    }

    private final class SpyPluginRegistrar: NSObject, FlutterPluginRegistrar {
        private let baseRegistrar: FlutterPluginRegistrar
        private let spyMessenger: SpyBinaryMessenger
        var publishedValue: NSObject?
        var addedDelegate: FlutterPlugin?

        init(baseRegistrar: FlutterPluginRegistrar, messenger: SpyBinaryMessenger) {
            self.baseRegistrar = baseRegistrar
            spyMessenger = messenger
        }

        var viewController: UIViewController? { nil }
        var engineIdentifier: Int64 { 0 }

        func messenger() -> FlutterBinaryMessenger {
            spyMessenger
        }

        func textures() -> FlutterTextureRegistry {
            baseRegistrar.textures()
        }

        func register(_: FlutterPlatformViewFactory, withId _: String) {}

        func register(
            _: FlutterPlatformViewFactory,
            withId _: String,
            gestureRecognizersBlockingPolicy _: FlutterPlatformViewGestureRecognizersBlockingPolicy
        ) {}

        func publish(_ value: NSObject) {
            publishedValue = value
        }

        func addMethodCallDelegate(_ delegate: FlutterPlugin, channel _: FlutterMethodChannel) {
            addedDelegate = delegate
        }

        func addApplicationDelegate(_: FlutterPlugin) {}

        func addSceneDelegate(_: FlutterSceneLifeCycleDelegate) {}

        func lookupKey(forAsset asset: String) -> String {
            asset
        }

        func lookupKey(forAsset asset: String, fromPackage _: String) -> String {
            asset
        }

        func valuePublished(byPlugin _: String) -> NSObject? {
            publishedValue
        }
    }

    private final class SynchronizedNetworkRequests {
        private let lock = NSLock()
        private var requests: [[String: Any]] = []
        private var onRequest: (([String: Any]) -> Void)?

        func setOnRequest(_ handler: (([String: Any]) -> Void)?) {
            lock.withLock { onRequest = handler }
        }

        func record(event: PostHogEvent) {
            guard event.event == "$snapshot",
                  event.properties["$snapshot_source"] as? String == "mobile",
                  let snapshots = event.properties["$snapshot_data"] as? [[String: Any]]
            else {
                return
            }
            for snapshot in snapshots {
                guard snapshot["type"] as? Int == 6,
                      snapshot["timestamp"] as? Int64 == 1_700_000_000_000,
                      let data = snapshot["data"] as? [String: Any],
                      data["plugin"] as? String == "rrweb/network@1",
                      let payload = data["payload"] as? [String: Any],
                      let batch = payload["requests"] as? [[String: Any]]
                else {
                    continue
                }
                for req in batch {
                    let handler = lock.withLock { () -> (([String: Any]) -> Void)? in
                        requests.append(req)
                        return onRequest
                    }
                    handler?(req)
                }
            }
        }

        var all: [[String: Any]] {
            lock.withLock { requests }
        }
    }

    /// Sets up the real SDK with session replay on and the given network options allowed remotely.
    private func startActiveReplay(
        capturing captured: SynchronizedNetworkRequests,
        remoteTiming: Bool = true,
        remoteHeaders: Bool = true,
        remoteBodies: Bool = true
    ) throws -> PostHogSessionReplayNetworkCaptureState {
        try StubRemoteConfigURLProtocol.setRemoteConfig([
            "sessionRecording": [
                "endpoint": "/s/",
                "networkPayloadCapture": [
                    "recordHeaders": remoteHeaders,
                    "recordBody": remoteBodies,
                ],
            ],
            "capturePerformance": [
                "network_timing": remoteTiming,
            ],
        ])
        addTeardownBlock { try? StubRemoteConfigURLProtocol.setRemoteConfig(nil) }

        let config = PostHogConfig(
            projectToken: "e2e-wrapper-network-\(UUID().uuidString)",
            host: "https://e2e-wrapper-network.posthog.test"
        )
        config.sessionReplay = true
        config.sessionReplayConfig.captureNetworkTelemetry = false
        config.preloadFeatureFlags = false
        config.captureApplicationLifecycleEvents = false
        config.captureScreenViews = false
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [StubRemoteConfigURLProtocol.self]
        config.urlSessionConfiguration = sessionConfig
        config.setBeforeSend { event in
            captured.record(event: event)
            return nil
        }

        PostHogSDK.shared.close()
        let replayReady = expectation(description: "replay active with the remote network config")
        replayReady.assertForOverFulfill = false
        let isReady: @Sendable (PostHogSessionReplayNetworkCaptureState) -> Bool = { state in
            state.replayActive
                && state.remoteNetworkTimingEnabled == remoteTiming
                && state.remoteRecordHeaders == remoteHeaders
                && state.remoteRecordBody == remoteBodies
        }
        let unsubscribe = PostHogSDK.shared.onSessionReplayNetworkCaptureStateChanged { state in
            if isReady(state) {
                replayReady.fulfill()
            }
        }
        addTeardownBlock {
            unsubscribe()
            PostHogSDK.shared.close()
        }

        PostHogSDK.shared.setup(config)
        PostHogSDK.shared.startSession()
        if isReady(PostHogSDK.shared.sessionReplayNetworkCaptureState()) {
            replayReady.fulfill()
        }
        wait(for: [replayReady], timeout: 5)

        let activeState = PostHogSDK.shared.sessionReplayNetworkCaptureState()
        XCTAssertTrue(isReady(activeState))
        return activeState
    }

    func testSendNetworkEventProductionPathCapturesActiveAndDropsStaleGenerations() throws {
        let captured = SynchronizedNetworkRequests()
        let activeState = try startActiveReplay(capturing: captured)

        // Production path: wrapperNetworkRecordCapturer is not overridden.
        let plugin = PosthogFlutterPlugin()
        XCTAssertNil(plugin.wrapperNetworkRecordCapturer)

        func sendProductionEvent(
            url: String,
            state: PostHogSessionReplayNetworkCaptureState
        ) {
            var arguments = activeNetworkArguments(url: url, state: state)
            arguments["requestHeaders"] = ["x-req": "req-val"]
            arguments["responseHeaders"] = ["x-res": "res-val"]
            arguments["requestBody"] = #"{"hello":"world"}"#
            arguments["responseBody"] = #"{"ok":true}"#
            XCTAssertNil(networkEventReply(from: plugin, arguments))
        }

        let firstCaptured = expectation(description: "active record captured via production path")
        captured.setOnRequest { req in
            if req["name"] as? String == "https://x.test/e2e-active" {
                firstCaptured.fulfill()
            }
        }
        sendProductionEvent(url: "https://x.test/e2e-active", state: activeState)
        wait(for: [firstCaptured], timeout: 5)

        let activeReq = try XCTUnwrap(captured.all.first)
        XCTAssertEqual(activeReq["name"] as? String, "https://x.test/e2e-active")
        XCTAssertEqual(activeReq["requestHeaders"] as? [String: String], ["x-req": "req-val"])
        XCTAssertEqual(activeReq["responseHeaders"] as? [String: String], ["x-res": "res-val"])
        XCTAssertEqual(activeReq["requestBody"] as? String, #"{"hello":"world"}"#)
        XCTAssertEqual(activeReq["responseBody"] as? String, #"{"ok":true}"#)

        // Rotate generations: stale-generation record must be dropped while fresh-generation record succeeds.
        PostHogSDK.shared.stopSessionRecording()
        PostHogSDK.shared.startSessionRecording(resumeCurrent: true)
        let restartedState = PostHogSDK.shared.sessionReplayNetworkCaptureState()
        XCTAssertTrue(restartedState.replayActive)
        XCTAssertEqual(restartedState.stopGeneration, activeState.stopGeneration + 1)
        XCTAssertEqual(restartedState.replayActivationGeneration, activeState.replayActivationGeneration + 1)

        let freshCaptured = expectation(description: "fresh record captured after stale record dropped")
        captured.setOnRequest { req in
            if req["name"] as? String == "https://x.test/e2e-fresh" {
                freshCaptured.fulfill()
            }
        }
        sendProductionEvent(url: "https://x.test/e2e-stale", state: activeState)
        sendProductionEvent(url: "https://x.test/e2e-fresh", state: restartedState)
        wait(for: [freshCaptured], timeout: 5)

        XCTAssertEqual(
            captured.all.compactMap { $0["name"] as? String },
            ["https://x.test/e2e-active", "https://x.test/e2e-fresh"]
        )
    }

    func testSendNetworkEventCapturesNothingWhenRemoteTimingIsOff() throws {
        let captured = SynchronizedNetworkRequests()
        let state = try startActiveReplay(capturing: captured, remoteTiming: false)
        let nothingCaptured = expectation(description: "record captured with remote timing off")
        nothingCaptured.isInverted = true
        captured.setOnRequest { _ in nothingCaptured.fulfill() }

        XCTAssertNil(networkEventReply(from: PosthogFlutterPlugin(), payloadArguments(state: state)))

        wait(for: [nothingCaptured], timeout: 0.5)
        XCTAssertTrue(captured.all.isEmpty)
    }

    func testSendNetworkEventStripsThePayloadThatIsOffRemotely() throws {
        for (headers, bodies) in [(true, false), (false, true), (false, false)] {
            let captured = SynchronizedNetworkRequests()
            let state = try startActiveReplay(capturing: captured, remoteHeaders: headers, remoteBodies: bodies)
            let requestCaptured = expectation(description: "record captured")
            captured.setOnRequest { _ in requestCaptured.fulfill() }

            XCTAssertNil(networkEventReply(from: PosthogFlutterPlugin(), payloadArguments(state: state)))
            wait(for: [requestCaptured], timeout: 5)

            let request = try XCTUnwrap(captured.all.first)
            XCTAssertEqual(request["name"] as? String, "https://x.test/payload")
            for key in ["requestHeaders", "responseHeaders"] {
                XCTAssertEqual(request[key] != nil, headers, key)
            }
            for key in ["requestBody", "responseBody"] {
                XCTAssertEqual(request[key] != nil, bodies, key)
            }
        }
    }

    func testSendNetworkEventStripsThePayloadWhoseDisableGenerationIsStale() throws {
        let captured = SynchronizedNetworkRequests()
        let state = try startActiveReplay(capturing: captured)

        for (staleHeaders, staleBodies) in [(true, false), (false, true), (false, false)] {
            let requestCaptured = expectation(description: "record captured")
            captured.setOnRequest { _ in requestCaptured.fulfill() }
            var arguments = payloadArguments(state: state)
            arguments["headersDisableGeneration"] = state.headersDisableGeneration + (staleHeaders ? 1 : 0)
            arguments["bodyDisableGeneration"] = state.bodyDisableGeneration + (staleBodies ? 1 : 0)

            XCTAssertNil(networkEventReply(from: PosthogFlutterPlugin(), arguments))
            wait(for: [requestCaptured], timeout: 5)

            let request = try XCTUnwrap(captured.all.last)
            for key in ["requestHeaders", "responseHeaders"] {
                XCTAssertEqual(request[key] == nil, staleHeaders, "\(key), stale: \(staleHeaders), \(staleBodies)")
            }
            for key in ["requestBody", "responseBody"] {
                XCTAssertEqual(request[key] == nil, staleBodies, "\(key), stale: \(staleHeaders), \(staleBodies)")
            }
        }
    }

    func testSendNetworkEventRepliesOnlyAfterTheQueuedWorkHasRun() {
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }
        let queue = BlockedNetworkQueue(test: self)
        var replies: [Any?] = []
        queue.send(networkArguments()) { value in
            XCTAssertTrue(Thread.isMainThread)
            replies.append(value)
        }
        drainMainQueue()
        XCTAssertEqual(replies.count, 0)

        queue.release()
        drainMainQueue()

        XCTAssertEqual(queue.capturedAfterBlock, 1)
        XCTAssertEqual(replies.count, 1)
        XCTAssertNil(replies.first ?? nil)
    }

    func testSendNetworkEventRepliesWhenTheEngineDetachesWhileTheRecordIsQueued() throws {
        _ = startCapturingSnapshots()
        let previousInstance = PosthogFlutterPlugin.instance
        defer {
            PostHogSDK.shared.close()
            PosthogFlutterPlugin.instance = previousInstance
        }
        let engine = FlutterEngine(name: "posthog-network-reply-test")
        let baseRegistrar = try XCTUnwrap(engine.registrar(forPlugin: "PosthogFlutterPlugin"))
        let registrar = SpyPluginRegistrar(baseRegistrar: baseRegistrar, messenger: SpyBinaryMessenger())
        let queue = BlockedNetworkQueue(test: self)
        var replies = 0
        queue.send(networkArguments()) { _ in replies += 1 }

        queue.plugin.detachFromEngine(for: registrar)
        queue.release()
        drainMainQueue()

        XCTAssertEqual(replies, 1)
    }

    func testSendNetworkEventRepliesWithSuccessWhenTheSdkRejectsTheRecord() {
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }
        let plugin = PosthogFlutterPlugin()
        plugin.wrapperNetworkRecordCapturer = { _, _, _, _, _, _, _, _ in false }
        var arguments = networkArguments()
        arguments["responseBody"] = "res"

        XCTAssertNil(networkEventReply(from: plugin, arguments))
    }

    func testSendNetworkEventRetriesWithoutBodiesWhenTheSdkRejectsTheRecord() throws {
        struct RecordedCall {
            let request: [String: Any]
            let timestamp: Date
            let mirrorState: PostHogWrapperNetworkStartMirrorState
            let generations: [UInt64?]
        }
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        let bodies = ["requestBody": "req", "responseBody": "res"]
        for body in bodies {
            var calls: [RecordedCall] = []
            let plugin = PosthogFlutterPlugin()
            plugin.wrapperNetworkRecordCapturer = { request, timestamp, mirrorState, actGen, stopGen, lifecycleGen, headersGen, bodyGen in
                calls.append(RecordedCall(
                    request: request,
                    timestamp: timestamp,
                    mirrorState: mirrorState,
                    generations: [actGen.map(UInt64.init), stopGen.map(UInt64.init), lifecycleGen.map(UInt64.init), headersGen, bodyGen]
                ))
                return request["requestBody"] == nil && request["responseBody"] == nil
            }
            var arguments = networkArguments()
            arguments["requestHeaders"] = ["x-test": "1"]
            arguments[body.key] = body.value
            arguments["startMirrorState"] = "active"
            arguments["replayActivationGeneration"] = 4
            arguments["stopGeneration"] = 2
            arguments["lifecycleGeneration"] = 7
            arguments["headersDisableGeneration"] = 6
            arguments["bodyDisableGeneration"] = 9

            plugin.handle(FlutterMethodCall(methodName: "sendNetworkEvent", arguments: arguments)) { _ in }
            plugin.drainDispatchQueueForTesting()

            XCTAssertEqual(calls.count, 2, body.key)
            let first = try XCTUnwrap(calls.first)
            let retry = try XCTUnwrap(calls.last)
            XCTAssertEqual(first.request[body.key] as? String, body.value)
            var expected = first.request
            expected[body.key] = nil
            XCTAssertEqual(retry.request as NSDictionary, expected as NSDictionary)
            XCTAssertEqual(retry.timestamp, first.timestamp)
            XCTAssertEqual(retry.mirrorState, .active)
            XCTAssertEqual(retry.generations, [4, 2, 7, 6, 9])
        }
    }

    func testSendNetworkEventRetriesARejectedRecordAtMostOnceAndOnlyWithBodies() {
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        for (body, expectedCalls) in [("res", 2), (nil, 1)] as [(String?, Int)] {
            var calls = 0
            let plugin = PosthogFlutterPlugin()
            plugin.wrapperNetworkRecordCapturer = { _, _, _, _, _, _, _, _ in
                calls += 1
                return false
            }
            var arguments = networkArguments()
            arguments["responseBody"] = body

            plugin.handle(FlutterMethodCall(methodName: "sendNetworkEvent", arguments: arguments)) { _ in }
            plugin.drainDispatchQueueForTesting()

            XCTAssertEqual(calls, expectedCalls)
        }
    }

    func testSendNetworkEventKeepsTimingWhenTheSdkBodyLimitIsReached() throws {
        let captured = SynchronizedNetworkRequests()
        let state = try startActiveReplay(capturing: captured)
        let plugin = PosthogFlutterPlugin()
        let urls = (0 ..< 40).map { "https://x.test/\($0)" }

        let replayQueueHeld = expectation(description: "first record holds the SDK replay queue")
        let allCaptured = expectation(description: "every record captured")
        allCaptured.expectedFulfillmentCount = urls.count
        let release = DispatchSemaphore(value: 0)
        captured.setOnRequest { request in
            allCaptured.fulfill()
            if request["name"] as? String == urls[0] {
                replayQueueHeld.fulfill()
                release.wait()
            }
        }

        for url in urls {
            var arguments = activeNetworkArguments(url: url, state: state)
            arguments["responseHeaders"] = ["x-res": "1"]
            arguments["responseBody"] = "res"
            plugin.handle(FlutterMethodCall(methodName: "sendNetworkEvent", arguments: arguments)) { _ in }
            if url == urls[0] {
                wait(for: [replayQueueHeld], timeout: 5)
            }
        }
        plugin.drainDispatchQueueForTesting()
        release.signal()
        wait(for: [allCaptured], timeout: 5)

        XCTAssertEqual(captured.all.compactMap { $0["name"] as? String }, urls)
        XCTAssertTrue(captured.all.allSatisfy { $0["responseHeaders"] as? [String: String] == ["x-res": "1"] })
        // posthog-ios holds at most 32 records with bodies at a time.
        XCTAssertEqual(captured.all.map { $0["responseBody"] != nil }, urls.indices.map { $0 < 32 })
    }

    func testSendNetworkEventAfterRestrictedSetupDropsOnlyRecordsWithoutConfig() {
        setUpFromDart(restrictsNetworkRecords: true)

        XCTAssertEqual(capturedRecordCount(hasConfig: false), 0)
        XCTAssertEqual(capturedRecordCount(hasConfig: true), 1)
        XCTAssertEqual(capturedRecordCount(hasConfig: nil), 1)
    }

    func testSendNetworkEventWithoutConfigIsSentWhenNoSetupRestrictsRecords() {
        for restricts in [false, nil] {
            setUpFromDart(restrictsNetworkRecords: restricts)

            XCTAssertEqual(capturedRecordCount(hasConfig: false), 1)
        }
    }

    func testNetworkRecordRestrictionOutlivesALaterUnrestrictedSetup() {
        setUpFromDart(restrictsNetworkRecords: true)
        setUpFromDart(restrictsNetworkRecords: false)

        XCTAssertEqual(capturedRecordCount(hasConfig: false), 0)
    }

    func testCloseClearsTheNetworkRecordRestriction() {
        setUpFromDart(restrictsNetworkRecords: true)
        closeFromDart()
        setUpFromDart(restrictsNetworkRecords: false)

        XCTAssertEqual(capturedRecordCount(hasConfig: false), 1)
    }

    func testSetupRestrictsNetworkRecordsWhenTheSdkIsAlreadySetUp() {
        _ = startCapturingSnapshots()
        XCTAssertEqual(capturedRecordCount(hasConfig: false), 1)

        setUpFromDart(restrictsNetworkRecords: true)

        XCTAssertEqual(capturedRecordCount(hasConfig: false), 0)
    }

    func testRestrictedSetupDropsRecordsWithoutConfigThatAreAlreadyQueued() {
        _ = startCapturingSnapshots()
        let queue = BlockedNetworkQueue(test: self)
        queue.send(networkArguments(hasConfig: false))

        setUpFromDart(restrictsNetworkRecords: true)
        queue.release()

        XCTAssertEqual(queue.capturedAfterBlock, 0)
    }

    func testCloseDoesNotLetQueuedRestrictedRecordsReachTheNextSetup() throws {
        let captured = SynchronizedNetworkRequests()
        let state = try startActiveReplay(capturing: captured)
        setUpFromDart(restrictsNetworkRecords: true)
        let queue = BlockedNetworkQueue(test: self)
        var queued = activeNetworkArguments(url: "https://x.test/queued", state: state)
        queued["hasConfig"] = false
        queue.send(queued)
        queue.plugin.wrapperNetworkRecordCapturer = nil

        closeFromDart()
        let nextState = try startActiveReplay(capturing: captured)
        queue.release()

        let freshCaptured = expectation(description: "record of the next setup captured")
        captured.setOnRequest { _ in freshCaptured.fulfill() }
        queue.send(activeNetworkArguments(url: "https://x.test/fresh", state: nextState))
        wait(for: [freshCaptured], timeout: 5)
        XCTAssertEqual(captured.all.compactMap { $0["name"] as? String }, ["https://x.test/fresh"])
    }

    /// A plugin whose snapshot queue is held inside its first network record until `release()`.
    private final class BlockedNetworkQueue {
        let plugin = PosthogFlutterPlugin()
        private(set) var capturedAfterBlock = 0
        private let gate = DispatchSemaphore(value: 0)

        init(test: RunnerTests) {
            let blocked = test.expectation(description: "snapshot queue blocked")
            var isFirst = true
            plugin.wrapperNetworkRecordCapturer = { [unowned self] _, _, _, _, _, _, _, _ in
                if isFirst {
                    isFirst = false
                    blocked.fulfill()
                    gate.wait()
                } else {
                    capturedAfterBlock += 1
                }
                return true
            }
            send(test.networkArguments(hasConfig: true))
            test.wait(for: [blocked], timeout: 5)
        }

        func send(_ arguments: [String: Any], result: @escaping FlutterResult = { _ in }) {
            plugin.handle(FlutterMethodCall(methodName: "sendNetworkEvent", arguments: arguments), result: result)
        }

        func release() {
            gate.signal()
            plugin.drainDispatchQueueForTesting()
        }
    }

    private func setUpFromDart(restrictsNetworkRecords: Bool?) {
        var arguments: [String: Any] = [
            "projectToken": "network-event-test",
            "host": "http://127.0.0.1:1",
            "preloadFeatureFlags": false,
            "captureApplicationLifecycleEvents": false,
        ]
        arguments["restrictsNetworkRecords"] = restrictsNetworkRecords
        addTeardownBlock { self.closeFromDart() }
        PosthogFlutterPlugin().handle(FlutterMethodCall(methodName: "setup", arguments: arguments)) { _ in }
    }

    private func closeFromDart() {
        PosthogFlutterPlugin().handle(FlutterMethodCall(methodName: "close", arguments: nil)) { _ in }
    }

    /// Sends a record from another engine than the one that ran setup.
    private func capturedRecordCount(hasConfig: Bool?) -> Int {
        let (requests, reply) = sendNetworkEvent(networkArguments(hasConfig: hasConfig))
        XCTAssertNil(reply)
        return requests.count
    }

    private func payloadArguments(state: PostHogSessionReplayNetworkCaptureState) -> [String: Any] {
        var arguments = activeNetworkArguments(url: "https://x.test/payload", state: state)
        arguments["requestHeaders"] = ["x-req": "1"]
        arguments["responseHeaders"] = ["x-res": "2"]
        arguments["requestBody"] = "req"
        arguments["responseBody"] = "res"
        return arguments
    }

    private func activeNetworkArguments(
        url: String,
        state: PostHogSessionReplayNetworkCaptureState
    ) -> [String: Any] {
        var arguments = networkArguments()
        arguments["url"] = url
        arguments["startMirrorState"] = "active"
        arguments["replayActivationGeneration"] = state.replayActivationGeneration
        arguments["stopGeneration"] = state.stopGeneration
        arguments["lifecycleGeneration"] = state.lifecycleGeneration
        return arguments
    }

    private final class StubRemoteConfigURLProtocol: URLProtocol {
        private static let lock = NSLock()
        private static var responseBody: Data?

        static func setRemoteConfig(_ payload: [String: Any]?) throws {
            let data = try payload.map { try JSONSerialization.data(withJSONObject: $0) }
            lock.withLock {
                responseBody = data
            }
        }

        override class func canInit(with _: URLRequest) -> Bool {
            true
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            let data = Self.lock.withLock { Self.responseBody } ?? Data("{}".utf8)
            guard let url = request.url,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: 200,
                      httpVersion: "HTTP/1.1",
                      headerFields: ["Content-Type": "application/json"]
                  )
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private final class SpyBinaryMessenger: NSObject, FlutterBinaryMessenger {
        private var recordedCalls: [(channel: String, call: FlutterMethodCall)] = []
        var onMethodCall: ((String, FlutterMethodCall) -> Void)?

        var replayStateCalls: [FlutterMethodCall] {
            calls(on: "posthog_flutter/replay_state").filter { $0.method == "onSessionReplayStateChanged" }
        }

        func calls(on channel: String) -> [FlutterMethodCall] {
            recordedCalls.filter { $0.channel == channel }.map(\.call)
        }

        func send(onChannel channel: String, message: Data?) {
            record(message, on: channel)
        }

        func send(onChannel channel: String, message: Data?, binaryReply _: FlutterBinaryReply?) {
            record(message, on: channel)
        }

        func setMessageHandlerOnChannel(_: String, binaryMessageHandler _: FlutterBinaryMessageHandler?) -> FlutterBinaryMessengerConnection {
            0
        }

        func cleanUpConnection(_: FlutterBinaryMessengerConnection) {}

        private func record(_ message: Data?, on channel: String) {
            guard let message else {
                return
            }
            let call = FlutterStandardMethodCodec.sharedInstance().decodeMethodCall(message)
            recordedCalls.append((channel: channel, call: call))
            onMethodCall?(channel, call)
        }
    }

    func testCaptureWrapperReplayNetworkRecordDropsWhenNotSetUpOrReplayInactive() {
        let request: [String: Any] = [
            "name": "https://x.test/a",
            "method": "GET",
            "timestamp": Int64(1_700_000_000_000),
            "duration": Int64(100),
            "initiatorType": "fetch",
            "entryType": "resource",
        ]
        let date = Date(timeIntervalSince1970: 1_700_000_000)

        PostHogSDK.shared.close()
        XCTAssertFalse(
            PostHogSDK.shared.captureWrapperReplayNetworkRecord(
                request,
                timestamp: date,
                startMirrorState: .unknown
            )
        )

        let capture = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }
        XCTAssertFalse(
            PostHogSDK.shared.captureWrapperReplayNetworkRecord(
                request,
                timestamp: date,
                startMirrorState: .active,
                startReplayActivationGeneration: 1,
                startStopGeneration: 0,
                startLifecycleGeneration: 1
            )
        )
        XCTAssertTrue(capture.events.isEmpty)
    }

    func testGetTracingIdsReportsOptedOutBeforeSetupAndAfterClose() {
        PostHogSDK.shared.close()
        let plugin = PosthogFlutterPlugin()
        XCTAssertEqual(tracingIds(plugin)["optedOut"] as? Bool, true)

        _ = startCapturingSnapshots()
        XCTAssertEqual(tracingIds(plugin)["optedOut"] as? Bool, false)

        PostHogSDK.shared.close()
        XCTAssertEqual(tracingIds(plugin)["optedOut"] as? Bool, true)
    }

    func testGetTracingIdsFollowsOptOutAndOptIn() {
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }
        let plugin = PosthogFlutterPlugin()

        let optedIn = tracingIds(plugin)
        XCTAssertEqual(optedIn["optedOut"] as? Bool, false)
        XCTAssertFalse((optedIn["distinctId"] as? String ?? "").isEmpty)

        plugin.handle(FlutterMethodCall(methodName: "disable", arguments: nil)) { _ in }
        XCTAssertEqual(tracingIds(plugin)["optedOut"] as? Bool, true)

        plugin.handle(FlutterMethodCall(methodName: "enable", arguments: nil)) { _ in }
        XCTAssertEqual(tracingIds(plugin)["optedOut"] as? Bool, false)
    }

    private func sessionReplayState(_ plugin: PosthogFlutterPlugin) -> [String: Any] {
        var state: [String: Any] = [:]
        plugin.handle(FlutterMethodCall(methodName: "getSessionReplayState", arguments: nil)) { value in
            state = value as? [String: Any] ?? [:]
        }
        return state
    }

    private func tracingIds(_ plugin: PosthogFlutterPlugin) -> [String: Any] {
        var ids: [String: Any] = [:]
        plugin.handle(FlutterMethodCall(methodName: "getTracingIds", arguments: nil)) { value in
            ids = value as? [String: Any] ?? [:]
        }
        return ids
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5)
    }

    private final class CapturedEvents {
        var events: [PostHogEvent] = []
    }

    private func startCapturingSnapshots() -> CapturedEvents {
        let capture = CapturedEvents()
        let config = PostHogConfig(projectToken: "network-event-test", host: "http://127.0.0.1:1")
        config.preloadFeatureFlags = false
        config.captureApplicationLifecycleEvents = false
        config.setBeforeSend { event in
            if event.event == "$snapshot" {
                capture.events.append(event)
            }
            return nil
        }
        PostHogSDK.shared.close()
        PostHogSDK.shared.setup(config)
        return capture
    }

    private func networkArguments(hasConfig: Bool? = nil) -> [String: Any] {
        var arguments: [String: Any] = [
            "url": "https://x.test/a?b=1",
            "method": "POST",
            "statusCode": 201,
            "startTimestampMs": 1_700_000_000_000,
            "durationMs": 250,
            "transferSize": 512,
        ]
        arguments["hasConfig"] = hasConfig
        return arguments
    }

    /// Sends a record from a new plugin whose SDK call is stubbed.
    private func sendNetworkEvent(_ arguments: Any?) -> (requests: [[String: Any]], reply: Any?) {
        let plugin = PosthogFlutterPlugin()
        var requests: [[String: Any]] = []
        plugin.wrapperNetworkRecordCapturer = { request, _, _, _, _, _, _, _ in
            requests.append(request)
            return true
        }
        let reply = networkEventReply(from: plugin, arguments)
        return (requests, reply)
    }

    /// Sends a record and checks that it gets exactly one reply, on the main thread.
    private func networkEventReply(from plugin: PosthogFlutterPlugin, _ arguments: Any?) -> Any? {
        var replies: [Any?] = []
        plugin.handle(FlutterMethodCall(methodName: "sendNetworkEvent", arguments: arguments)) { value in
            XCTAssertTrue(Thread.isMainThread)
            replies.append(value)
        }
        plugin.drainDispatchQueueForTesting()
        drainMainQueue()
        XCTAssertEqual(replies.count, 1)
        return replies.first ?? nil
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5)
    }

    private func sendFullSnapshot(_ imageBytes: Data) -> Any? {
        let call = FlutterMethodCall(
            methodName: "sendFullSnapshot",
            arguments: ["imageBytes": FlutterStandardTypedData(bytes: imageBytes), "id": 1, "x": 0, "y": 0]
        )
        let replied = expectation(description: "reply")
        var reply: Any?
        PosthogFlutterPlugin().handle(call) { value in
            reply = value
            replied.fulfill()
        }
        wait(for: [replied], timeout: 5)
        return reply
    }
}
