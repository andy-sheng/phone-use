package cn.andysheng.phoneuse.remote

import java.util.Locale

/**
 * A message in the user's language: Simplified Chinese, or English for every other language, as
 * the app's own text. This module has no Android resources, so both are written where they are used.
 */
internal fun localized(english: String, chinese: String): String =
    if (isSimplifiedChinese(Locale.getDefault())) chinese else english

internal fun isSimplifiedChinese(locale: Locale): Boolean = locale.language == "zh" &&
    (locale.script == "Hans" || locale.script.isEmpty() && locale.country !in setOf("TW", "HK", "MO"))
