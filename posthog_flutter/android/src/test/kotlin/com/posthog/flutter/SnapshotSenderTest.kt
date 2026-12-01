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
}
