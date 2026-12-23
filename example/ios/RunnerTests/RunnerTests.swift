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
        let capture = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        let invalidArguments: [Any?] = [
            nil,
            ["url": "https://x.test/a"],
            ["url": "https://x.test/a", "method": "GET", "startTimestampMs": 1000],
            ["url": "https://x.test/a", "method": "GET", "startTimestampMs": "1000", "durationMs": 250],
            ["url": 1, "method": "GET", "startTimestampMs": 1000, "durationMs": 250],
        ]

        for arguments in invalidArguments {
            let (plugin, reply) = sendNetworkEvent(arguments, gateOpen: true)
            let error = reply as? FlutterError
            XCTAssertNotNil(error, "arguments: \(String(describing: arguments))")
            XCTAssertEqual(error?.code, "PosthogFlutterException")
            plugin.drainDispatchQueueForTesting()
        }

        XCTAssertTrue(capture.events.isEmpty)
    }

    func testSendNetworkEventCapturesNothingWhenGateIsClosed() {
        let capture = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        let (plugin, reply) = sendNetworkEvent(networkArguments(), gateOpen: false)
        plugin.drainDispatchQueueForTesting()

        XCTAssertNil(reply)
        XCTAssertTrue(capture.events.isEmpty)
    }

    func testSendNetworkEventCapturesSnapshotWhenGateIsOpen() throws {
        let capture = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        let (plugin, reply) = sendNetworkEvent(networkArguments(), gateOpen: true)
        plugin.drainDispatchQueueForTesting()

        XCTAssertNil(reply)
        XCTAssertEqual(capture.events.count, 1)
        let event = try XCTUnwrap(capture.events.first)
        XCTAssertEqual(event.event, "$snapshot")
        XCTAssertEqual(event.properties["$snapshot_source"] as? String, "mobile")

        let snapshots = try XCTUnwrap(event.properties["$snapshot_data"] as? [[String: Any]])
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots.first?["type"] as? Int, 6)
        XCTAssertEqual(snapshots.first?["timestamp"] as? Int64, 1_700_000_000_000)

        let data = try XCTUnwrap(snapshots.first?["data"] as? [String: Any])
        XCTAssertEqual(data["plugin"] as? String, "rrweb/network@1")
        let payload = try XCTUnwrap(data["payload"] as? [String: Any])
        let requests = try XCTUnwrap(payload["requests"] as? [[String: Any]])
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
        let capture = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        var arguments = networkArguments()
        arguments["statusCode"] = nil
        arguments["transferSize"] = 0
        let (plugin, reply) = sendNetworkEvent(arguments, gateOpen: true)
        plugin.drainDispatchQueueForTesting()

        XCTAssertNil(reply)
        let snapshots = try XCTUnwrap(capture.events.first?.properties["$snapshot_data"] as? [[String: Any]])
        let data = try XCTUnwrap(snapshots.first?["data"] as? [String: Any])
        let payload = try XCTUnwrap(data["payload"] as? [String: Any])
        let request = try XCTUnwrap((payload["requests"] as? [[String: Any]])?.first)
        XCTAssertEqual(request["name"] as? String, "https://x.test/a?b=1")
        XCTAssertNil(request["responseStatus"])
        XCTAssertNil(request["transferSize"])
    }

    func testDefaultNetworkCaptureGateIsClosedWhenPostHogIsNotSetUp() {
        PostHogSDK.shared.close()

        XCTAssertFalse(PosthogFlutterPlugin().networkCaptureGate())
    }

    func testSendNetworkEventAttachesHeadersAndBodiesAndOmitsEmptyOrAbsentValues() throws {
        let capture = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        var withPayloads = networkArguments()
        withPayloads["requestHeaders"] = ["content-type": "application/json", "ignored-non-string": 42]
        withPayloads["responseHeaders"] = ["x-trace-id": "abc"]
        withPayloads["requestBody"] = #"{"ok":true}"#
        withPayloads["responseBody"] = ""
        let (plugin1, reply1) = sendNetworkEvent(withPayloads, gateOpen: true)
        plugin1.drainDispatchQueueForTesting()

        XCTAssertNil(reply1)
        let req1 = try XCTUnwrap(capturedNetworkRequest(from: capture.events.last))
        XCTAssertEqual(req1["requestHeaders"] as? [String: String], ["content-type": "application/json"])
        XCTAssertEqual(req1["responseHeaders"] as? [String: String], ["x-trace-id": "abc"])
        XCTAssertEqual(req1["requestBody"] as? String, #"{"ok":true}"#)
        XCTAssertEqual(req1["responseBody"] as? String, "")

        var withoutPayloads = networkArguments()
        withoutPayloads["requestHeaders"] = [String: Any]()
        withoutPayloads["responseHeaders"] = ["non-string": 123]
        withoutPayloads["requestBody"] = NSNull()
        let (plugin2, reply2) = sendNetworkEvent(withoutPayloads, gateOpen: true)
        plugin2.drainDispatchQueueForTesting()

        XCTAssertNil(reply2)
        let req2 = try XCTUnwrap(capturedNetworkRequest(from: capture.events.last))
        XCTAssertNil(req2["requestHeaders"])
        XCTAssertNil(req2["responseHeaders"])
        XCTAssertNil(req2["requestBody"])
        XCTAssertNil(req2["responseBody"])
    }

    func testSendNetworkEventParsesMirrorStateAndGenerationsForWrapperCapturer() throws {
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
            plugin.wrapperNetworkRecordCapturer = { request, timestamp, mirrorState, actGen, stopGen, lifecycleGen in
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

            var reply: Any?
            plugin.handle(FlutterMethodCall(methodName: "sendNetworkEvent", arguments: arguments)) { value in
                reply = value
            }
            plugin.drainDispatchQueueForTesting()

            XCTAssertNil(reply)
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

    func testGetSessionReplayStateIncludesNetworkCaptureStateAndOptedOut() {
        _ = startCapturingSnapshots()
        defer { PostHogSDK.shared.close() }

        let plugin = PosthogFlutterPlugin()
        plugin.sessionReplayNetworkCaptureStateProvider = {
            PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                explicitlyStopped: true,
                replayActivationGeneration: 3,
                stopGeneration: 2,
                lifecycleGeneration: 5,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: false
            )
        }

        var state: [String: Any] = [:]
        plugin.handle(FlutterMethodCall(methodName: "getSessionReplayState", arguments: nil)) { value in
            state = value as? [String: Any] ?? [:]
        }

        XCTAssertEqual(state["isActive"] as? Bool, true)
        XCTAssertEqual(state["remoteNetworkTiming"] as? Bool, true)
        XCTAssertEqual(state["remoteNetworkHeaders"] as? Bool, true)
        XCTAssertEqual(state["remoteNetworkBodies"] as? Bool, false)
        XCTAssertEqual(state["explicitlyStopped"] as? Bool, true)
        XCTAssertEqual(state["replayActivationGeneration"] as? Int, 3)
        XCTAssertEqual(state["stopGeneration"] as? Int, 2)
        XCTAssertEqual(state["lifecycleGeneration"] as? Int, 5)
        XCTAssertEqual(state["optedOut"] as? Bool, false)

        plugin.handle(FlutterMethodCall(methodName: "disable", arguments: nil)) { _ in }
        plugin.handle(FlutterMethodCall(methodName: "getSessionReplayState", arguments: nil)) { value in
            state = value as? [String: Any] ?? [:]
        }
        XCTAssertEqual(state["optedOut"] as? Bool, true)

        plugin.handle(FlutterMethodCall(methodName: "enable", arguments: nil)) { _ in }
        plugin.handle(FlutterMethodCall(methodName: "getSessionReplayState", arguments: nil)) { value in
            state = value as? [String: Any] ?? [:]
        }
        XCTAssertEqual(state["optedOut"] as? Bool, false)
    }

    func testDetachFromEngineUnsubscribesReplayNetworkStateListener() throws {
        let config = PostHogConfig(projectToken: "detach-replay-state-test", host: "http://127.0.0.1:1")
        config.preloadFeatureFlags = false
        config.captureApplicationLifecycleEvents = false
        config.sessionReplay = true
        config.setBeforeSend { _ in nil }
        PostHogSDK.shared.close()
        PostHogSDK.shared.setup(config)
        defer { PostHogSDK.shared.close() }

        let engine = FlutterEngine(name: "posthog-detach-test")
        let registrar = try XCTUnwrap(engine.registrar(forPlugin: "PosthogFlutterPlugin"))
        let messenger = SpyBinaryMessenger()
        let plugin = PosthogFlutterPlugin()
        plugin.channel = FlutterMethodChannel(name: "posthog_flutter", binaryMessenger: messenger)

        let beforeDetach = expectation(description: "replay state pushed before detach")
        beforeDetach.assertForOverFulfill = false
        messenger.onMethodCall = { call in
            if call.method == "onSessionReplayStateChanged" {
                beforeDetach.fulfill()
            }
        }
        PostHogSDK.shared.stopSessionRecording()
        wait(for: [beforeDetach], timeout: 5)
        let countBeforeDetach = messenger.recordedCalls.filter { $0.method == "onSessionReplayStateChanged" }.count
        XCTAssertGreaterThan(countBeforeDetach, 0)

        plugin.detachFromEngine(for: registrar)
        PostHogSDK.shared.startSessionRecording(resumeCurrent: true)
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async {
            drained.fulfill()
        }
        wait(for: [drained], timeout: 5)

        let countAfterDetach = messenger.recordedCalls.filter { $0.method == "onSessionReplayStateChanged" }.count
        XCTAssertEqual(countAfterDetach, countBeforeDetach)
    }

    private final class SpyBinaryMessenger: NSObject, FlutterBinaryMessenger {
        var recordedCalls: [FlutterMethodCall] = []
        var onMethodCall: ((FlutterMethodCall) -> Void)?

        func send(onChannel _: String, message: Data?) {
            record(message)
        }

        func send(onChannel _: String, message: Data?, binaryReply _: FlutterBinaryReply?) {
            record(message)
        }

        func setMessageHandlerOnChannel(_: String, binaryMessageHandler _: FlutterBinaryMessageHandler?) -> FlutterBinaryMessengerConnection {
            0
        }

        func cleanUpConnection(_: FlutterBinaryMessengerConnection) {}

        private func record(_ message: Data?) {
            guard let message else {
                return
            }
            let call = FlutterStandardMethodCodec.sharedInstance().decodeMethodCall(message)
            recordedCalls.append(call)
            onMethodCall?(call)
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

    private func tracingIds(_ plugin: PosthogFlutterPlugin) -> [String: Any] {
        var ids: [String: Any] = [:]
        plugin.handle(FlutterMethodCall(methodName: "getTracingIds", arguments: nil)) { value in
            ids = value as? [String: Any] ?? [:]
        }
        return ids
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

    private func networkArguments() -> [String: Any] {
        [
            "url": "https://x.test/a?b=1",
            "method": "POST",
            "statusCode": 201,
            "startTimestampMs": 1_700_000_000_000,
            "durationMs": 250,
            "transferSize": 512,
        ]
    }

    private func capturedNetworkRequest(from event: PostHogEvent?) -> [String: Any]? {
        let snapshots = event?.properties["$snapshot_data"] as? [[String: Any]]
        let data = snapshots?.first?["data"] as? [String: Any]
        let payload = data?["payload"] as? [String: Any]
        return (payload?["requests"] as? [[String: Any]])?.first
    }

    private func sendNetworkEvent(_ arguments: Any?, gateOpen: Bool) -> (PosthogFlutterPlugin, Any?) {
        let plugin = PosthogFlutterPlugin()
        plugin.networkCaptureGate = { gateOpen }
        var reply: Any?
        plugin.handle(FlutterMethodCall(methodName: "sendNetworkEvent", arguments: arguments)) { value in
            reply = value
        }
        return (plugin, reply)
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
