package com.posthog.flutter

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import com.posthog.android.internal.base64
import com.posthog.internal.replay.RREvent
import com.posthog.internal.replay.RRFullSnapshotEvent
import com.posthog.internal.replay.RRMetaEvent
import com.posthog.internal.replay.RRPluginEvent
import com.posthog.internal.replay.RRWireframe
import com.posthog.internal.replay.capture

internal const val DEFAULT_SCREENSHOT_COMPRESSION_QUALITY = 30

class SnapshotSender(
    private val wallClockMillis: () -> Long = { System.currentTimeMillis() },
    private val currentTimeMillis: () -> Long = { System.currentTimeMillis() },
) {
    fun sendFullSnapshot(
        imageBytes: ByteArray,
        id: Int,
        x: Int,
        y: Int,
        timestampMs: Long = currentTimeMillis(),
        width: Int? = null,
        height: Int? = null,
        quality: Int = DEFAULT_SCREENSHOT_COMPRESSION_QUALITY,
        masked: Boolean = false,
    ) {
        listOf(buildFullSnapshot(imageBytes, id, x, y, timestampMs, width, height, quality, masked)).capture()
    }

    internal fun buildFullSnapshot(
        imageBytes: ByteArray,
        id: Int,
        x: Int,
        y: Int,
        timestampMs: Long = currentTimeMillis(),
        width: Int? = null,
        height: Int? = null,
        quality: Int = DEFAULT_SCREENSHOT_COMPRESSION_QUALITY,
        masked: Boolean = false,
    ): RRFullSnapshotEvent {
        val bitmap =
            if (masked) {
                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size, bounds)
                require(bounds.outWidth > 0 && bounds.outHeight > 0)
                Bitmap.createBitmap(bounds.outWidth, bounds.outHeight, Bitmap.Config.ARGB_8888).apply {
                    eraseColor(Color.BLACK)
                }
            } else {
                requireNotNull(BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size))
            }
        try {
            val wireframe =
                RRWireframe(
                    id = id,
                    x = x,
                    y = y,
                    width = width ?: bitmap.width,
                    height = height ?: bitmap.height,
                    type = "screenshot",
                    base64 = bitmap.base64(quality = quality),
                )
            return RRFullSnapshotEvent(
                listOf(wireframe),
                initialOffsetTop = 0,
                initialOffsetLeft = 0,
                timestamp = timestampMs,
            )
        } finally {
            bitmap.recycle()
        }
    }

    fun sendMetaEvent(
        width: Int,
        height: Int,
        screen: String,
        timestampMs: Long = currentTimeMillis(),
    ) {
        val events = mutableListOf<RREvent>()
        events.add(buildMetaEvent(width, height, screen, timestampMs))

        events.capture()
    }

    fun sendNetworkEvent(
        url: String,
        method: String,
        statusCode: Int?,
        startTimestampMs: Long,
        durationMs: Long,
        transferSize: Long?,
    ) {
        listOf(buildNetworkEventOnReplayClock(url, method, statusCode, startTimestampMs, durationMs, transferSize)).capture()
    }

    // Dart stamps requests with the wall clock; frames use the replay clock.
    internal fun buildNetworkEventOnReplayClock(
        url: String,
        method: String,
        statusCode: Int?,
        startTimestampMs: Long,
        durationMs: Long,
        transferSize: Long?,
    ): RRPluginEvent {
        val shiftedStart = startTimestampMs + (currentTimeMillis() - wallClockMillis())
        return buildNetworkEvent(url, method, statusCode, shiftedStart, durationMs, transferSize)
    }

    internal fun buildNetworkEvent(
        url: String,
        method: String,
        statusCode: Int?,
        startTimestampMs: Long,
        durationMs: Long,
        transferSize: Long?,
    ): RRPluginEvent {
        val request =
            mutableMapOf<String, Any>(
                "name" to url,
                "method" to method,
                "timestamp" to startTimestampMs,
                "duration" to durationMs,
                "initiatorType" to "fetch",
                "entryType" to "resource",
            )
        statusCode?.let { request["responseStatus"] = it }
        if (transferSize != null && transferSize > 0) {
            request["transferSize"] = transferSize
        }
        return RRPluginEvent(
            "rrweb/network@1",
            mapOf("requests" to listOf(request)),
            startTimestampMs + durationMs,
        )
    }

    internal fun buildMetaEvent(
        width: Int,
        height: Int,
        screen: String,
        timestampMs: Long = currentTimeMillis(),
    ): RRMetaEvent =
        RRMetaEvent(
            href = screen,
            width = width,
            height = height,
            timestamp = timestampMs,
        )
}
