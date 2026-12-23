import Foundation
import PhoneUseRemote

private final class Anchor {}
#if SWIFT_PACKAGE
private let strings = LocalizedStrings(module: "PhoneUseApp", anchor: Anchor.self)
#else
private let strings = LocalizedStrings(resources: .main)
#endif

/// The app's text in its language; the English text is the key in Localizable.strings.
func L(_ text: String.LocalizationValue) -> String { strings[text] }

/// A message from phoneuse_network_debug.py in the app's language, from NetworkDebug.strings.
func localizedNetworkDebugMessage(_ message: String) -> String { strings.message(message, table: "NetworkDebug") }
