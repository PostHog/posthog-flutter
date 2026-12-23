import Flutter
import PostHog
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
