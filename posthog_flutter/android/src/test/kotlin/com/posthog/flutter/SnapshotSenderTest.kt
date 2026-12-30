package com.posthog.flutter

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

internal class SnapshotSenderTest {
    @Test
    fun buildMetaEvent_stampsWithTheInjectedClock() {
        val sender = SnapshotSender(currentTimeMillis = { 1234L })

        val metaEvent = sender.buildMetaEvent(width = 10, height = 20, screen = "Home")

        assertEquals(1234L, metaEvent.timestamp)
        val data = metaEvent.data as Map<*, *>
        assertEquals(10, data["width"])
        assertEquals(20, data["height"])
        assertEquals("Home", data["href"])
    }

    @Test
    fun buildMetaEvent_prefersAnExplicitTimestamp() {
        val sender = SnapshotSender(currentTimeMillis = { 1234L })

        val metaEvent = sender.buildMetaEvent(width = 1, height = 2, screen = "s", timestampMs = 99L)

        assertEquals(99L, metaEvent.timestamp)
    }

    @Test
    fun buildNetworkEvent_matchesThePayload() {
        val event = SnapshotSender().buildNetworkEvent("https://x.test/a?b=1", "GET", 200, 1000L, 250L, 512L)

        assertEquals(1250L, event.timestamp)
        val data = event.data as Map<*, *>
        assertEquals("rrweb/network@1", data["plugin"])
        val payload = data["payload"] as Map<*, *>
        val request = (payload["requests"] as List<*>).single() as Map<*, *>
        assertEquals("https://x.test/a?b=1", request["name"])
        assertEquals("GET", request["method"])
        assertEquals(200, request["responseStatus"])
        assertEquals(1000L, request["timestamp"])
        assertEquals(250L, request["duration"])
        assertEquals("fetch", request["initiatorType"])
        assertEquals("resource", request["entryType"])
        assertEquals(512L, request["transferSize"])
    }

    @Test
    fun buildNetworkEventOnReplayClock_shiftsStartByTheClockOffset() {
        val sender = SnapshotSender(currentTimeMillis = { 5_000L }, wallClockMillis = { 2_000L })

        val event = sender.buildNetworkEventOnReplayClock("u", "GET", 200, 1_000L, 250L, null)

        val request = (((event.data as Map<*, *>)["payload"] as Map<*, *>)["requests"] as List<*>).single() as Map<*, *>
        assertEquals(4_000L, request["timestamp"])
        assertEquals(4_250L, event.timestamp)
    }

    @Test
    fun buildNetworkEvent_omitsNullStatusAndUnknownTransferSize() {
        listOf(null, 0L).forEach { size ->
            val event = SnapshotSender().buildNetworkEvent("u", "POST", null, 1L, 2L, size)
            val request = (((event.data as Map<*, *>)["payload"] as Map<*, *>)["requests"] as List<*>).single() as Map<*, *>
            assertFalse(request.containsKey("responseStatus"))
            assertFalse(request.containsKey("transferSize"))
            assertTrue(request.containsKey("name"))
        }
    }

    @Test
    fun buildNetworkEvent_includesHeadersAndBodiesWhenPresent() {
        val requestHeaders = mapOf("accept" to "application/json")
        val responseHeaders = mapOf("content-type" to "application/json")
        val event =
            SnapshotSender().buildNetworkEvent(
                url = "https://x.test/items",
                method = "POST",
                statusCode = 201,
                startTimestampMs = 1_000L,
                durationMs = 250L,
                transferSize = 512L,
                requestHeaders = requestHeaders,
                responseHeaders = responseHeaders,
                requestBody = """{"a":1}""",
                responseBody = """{"ok":true}""",
            )

        val request = (((event.data as Map<*, *>)["payload"] as Map<*, *>)["requests"] as List<*>).single() as Map<*, *>
        assertEquals(requestHeaders, request["requestHeaders"])
        assertEquals(responseHeaders, request["responseHeaders"])
        assertEquals("""{"a":1}""", request["requestBody"])
        assertEquals("""{"ok":true}""", request["responseBody"])
    }

    @Test
    fun buildNetworkEvent_omitsNullBodiesAndNullOrEmptyHeaders() {
        listOf(null, emptyMap<String, String>()).forEach { headers ->
            val event =
                SnapshotSender().buildNetworkEvent(
                    url = "https://x.test/empty",
                    method = "GET",
                    statusCode = 200,
                    startTimestampMs = 1_000L,
                    durationMs = 10L,
                    transferSize = null,
                    requestHeaders = headers,
                    responseHeaders = headers,
                    requestBody = null,
                    responseBody = null,
                )
            val request = (((event.data as Map<*, *>)["payload"] as Map<*, *>)["requests"] as List<*>).single() as Map<*, *>
            assertFalse(request.containsKey("requestHeaders"))
            assertFalse(request.containsKey("responseHeaders"))
            assertFalse(request.containsKey("requestBody"))
            assertFalse(request.containsKey("responseBody"))
        }
    }

    @Test
    fun buildNetworkRequestItemOnReplayClock_shiftsTimestampAndReturnsEventTimestamp() {
        val sender = SnapshotSender(currentTimeMillis = { 5_000L }, wallClockMillis = { 2_000L })
        val requestHeaders = mapOf("x-req" to "1")

        val (requestItem, eventTimestamp) =
            sender.buildNetworkRequestItemOnReplayClock(
                url = "https://x.test/clock",
                method = "PUT",
                statusCode = 204,
                startTimestampMs = 1_000L,
                durationMs = 250L,
                transferSize = 128L,
                requestHeaders = requestHeaders,
                responseHeaders = emptyMap(),
                requestBody = "req-body",
                responseBody = null,
            )

        assertEquals(4_000L, requestItem["timestamp"])
        assertEquals(4_250L, eventTimestamp)
        assertEquals("https://x.test/clock", requestItem["name"])
        assertEquals("PUT", requestItem["method"])
        assertEquals(204, requestItem["responseStatus"])
        assertEquals(128L, requestItem["transferSize"])
        assertEquals(requestHeaders, requestItem["requestHeaders"])
        assertFalse(requestItem.containsKey("responseHeaders"))
        assertEquals("req-body", requestItem["requestBody"])
        assertFalse(requestItem.containsKey("responseBody"))
    }
}
