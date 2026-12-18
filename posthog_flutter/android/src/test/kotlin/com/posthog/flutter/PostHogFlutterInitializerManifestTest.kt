package com.posthog.flutter

import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import kotlin.test.assertEquals

class PostHogFlutterInitializerManifestTest {
    @Test
    fun manifest_startupEntry_namesTheInitializerClass() {
        val manifest =
            DocumentBuilderFactory
                .newInstance()
                .apply { isNamespaceAware = true }
                .newDocumentBuilder()
                .parse(File("src/main/AndroidManifest.xml"))
        val metaData = manifest.getElementsByTagName("meta-data")
        val startupEntries =
            (0 until metaData.length)
                .map { metaData.item(it) as Element }
                .filter { it.getAttributeNS(ANDROID_NS, "value") == "androidx.startup" }
                .map { it.getAttributeNS(ANDROID_NS, "name") }

        assertEquals(listOf(PostHogFlutterInitializer::class.java.name), startupEntries)
    }

    private companion object {
        const val ANDROID_NS = "http://schemas.android.com/apk/res/android"
    }
}
