import Foundation

/// The app's text in its language; the English text is the key in Localizable.strings.
func L(_ text: String.LocalizationValue) -> String { String(localized: text) }
