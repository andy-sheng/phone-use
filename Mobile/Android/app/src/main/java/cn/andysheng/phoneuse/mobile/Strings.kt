package cn.andysheng.phoneuse.mobile

import androidx.annotation.StringRes

/** Text for code outside composables, in the app's language. Composables use `stringResource`. */
fun string(@StringRes id: Int, vararg arguments: Any): String = Strings.lookup(id, arguments)

/** Set by [PhoneUseApplication]. JVM tests have no resources, so there a text is its number. */
internal object Strings {
    var lookup: (Int, Array<out Any>) -> String = { id, arguments -> (listOf<Any>(id) + arguments).joinToString() }
}
