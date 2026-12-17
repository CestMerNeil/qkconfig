import Foundation

enum AppLanguage: String {
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    var locale: Locale { Locale(identifier: rawValue) }
}

func appLocalized(_ key: String.LocalizationValue) -> LocalizedStringResource {
    LocalizedStringResource(key, bundle: .atURL(Bundle.module.bundleURL))
}

func appLocalized(key: String) -> LocalizedStringResource {
    appLocalized(String.LocalizationValue(stringLiteral: key))
}
