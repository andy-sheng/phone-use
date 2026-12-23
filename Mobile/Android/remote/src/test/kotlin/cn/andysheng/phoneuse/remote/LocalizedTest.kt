package cn.andysheng.phoneuse.remote

import org.junit.Assert.assertEquals
import org.junit.Test
import java.util.Locale

class LocalizedTest {
    @Test
    fun onlySimplifiedChineseReadsInChinese() {
        val expected = mapOf("zh-CN" to true, "zh-SG" to true, "zh-Hans-TW" to true, "zh" to true,
                             "zh-TW" to false, "zh-HK" to false, "zh-Hant-CN" to false, "en-US" to false, "ja-JP" to false)
        assertEquals(expected, expected.mapValues { isSimplifiedChinese(Locale.forLanguageTag(it.key)) })
    }

    @Test
    fun messagesFollowTheLanguage() {
        val before = Locale.getDefault()
        try {
            Locale.setDefault(Locale.SIMPLIFIED_CHINESE)
            assertEquals("连接超时", RemoteError.TimedOut().message)
            Locale.setDefault(Locale.FRANCE)
            assertEquals("The connection timed out", RemoteError.TimedOut().message)
        } finally {
            Locale.setDefault(before)
        }
    }
}
