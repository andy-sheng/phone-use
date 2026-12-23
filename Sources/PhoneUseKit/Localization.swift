import Foundation
import PhoneUseRemote

private final class Anchor {}
private let strings = LocalizedStrings(module: "PhoneUseKit", anchor: Anchor.self)

/// This module's text in the app's language; the English text is the key in Localizable.strings.
func L(_ text: String.LocalizationValue) -> String { strings[text] }

/// A message from the device daemon in the app's language, from Daemon.strings.
public func localizedDaemonMessage(_ message: String) -> String { strings.message(message, table: "Daemon") }
