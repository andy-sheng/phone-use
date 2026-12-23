import Foundation
import PhoneUseRemote

private final class Anchor {}
private let strings = LocalizedStrings(module: "PhoneUseUI", anchor: Anchor.self)

/// This module's text in the app's language; the English text is the key in Localizable.strings.
func L(_ text: String.LocalizationValue) -> String { strings[text] }
