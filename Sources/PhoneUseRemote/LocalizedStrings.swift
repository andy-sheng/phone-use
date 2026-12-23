import Foundation

/// One module's text in the language the app runs in, from the `Localizable` tables in its
/// `Resources`. The English text is the key, so text without a translation shows in English.
///
/// `Bundle.module` does not serve here: it traps when its bundle is missing, as it is for the
/// command line tools inside the app, and it can pick another language than the main bundle. The
/// tools and the tests, whose main bundles have no translations, always get English.
public struct LocalizedStrings: @unchecked Sendable {
    public let bundle: Bundle
    public let locale: Locale

    /// A package module's text; `anchor` is any class of that module.
    public init(module: String, anchor: AnyClass) {
        let code = Bundle(for: anchor)
        let folders = [Bundle.main.resourceURL, Bundle.main.bundleURL, code.resourceURL, code.bundleURL.deletingLastPathComponent()]
        self.init(resources: folders.lazy.compactMap { $0 }
            .compactMap { Bundle(url: $0.appendingPathComponent("phone-use_\(module).bundle")) }.first ?? .main)
    }

    /// The text in `resources`, in the main bundle's language unless told otherwise.
    public init(resources: Bundle, languages: [String] = Bundle.main.preferredLocalizations) {
        let language = Bundle.preferredLocalizations(from: resources.localizations, forPreferences: languages).first ?? "en"
        bundle = resources.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)) ?? resources
        // Plural rules come from the locale; the current one also has the user's region settings.
        let requested = Locale(identifier: language)
        locale = Locale.current.language.languageCode == requested.language.languageCode ? .current : requested
    }

    public subscript(_ text: String.LocalizationValue) -> String {
        String(localized: text, bundle: bundle, locale: locale)
    }

    /// A message that one of the app's own Python processes wrote in English, translated with
    /// `table`. One that ends in a detail, such as "The capture was interrupted: …", is there as
    /// "…: %@"; one without a translation stays in English.
    public func message(_ text: String, table: String) -> String {
        if let translation = translation(of: text, table: table) { return translation }
        guard let colon = text.range(of: ": "),
              let format = translation(of: text[..<colon.upperBound] + "%@", table: table) else { return text }
        return String(format: format, String(text[colon.upperBound...]))
    }

    private func translation(of text: String, table: String) -> String? {
        let missing = "\u{0}"
        let found = bundle.localizedString(forKey: text, value: missing, table: table)
        return found == missing ? nil : found
    }
}

private final class Anchor {}
private let strings = LocalizedStrings(module: "PhoneUseRemote", anchor: Anchor.self)

/// This module's text in the app's language; the English text is the key in Localizable.strings.
/// Numbers are written as the region writes them, such as 62,487: pass a port, a code or anything
/// else that isn't a quantity as a string.
func L(_ text: String.LocalizationValue) -> String { strings[text] }
