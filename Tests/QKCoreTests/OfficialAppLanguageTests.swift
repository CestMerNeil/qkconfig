import Foundation
import Testing
@testable import QKCore

@Test(arguments: [
    ("[config]\nLCID=2052\n", "en_US", "zh-Hans", "qkConfigINI", Int32(2052)),
    ("[config]\nLCID=1033\n", "zh_CN", "en", "qkConfigINI", Int32(1033)),
    ("\u{feff}[config]\r\n LCID = \"2052\" ; preference\r\n", "en_GB", "zh-Hans", "qkConfigINI", Int32(2052)),
    ("[config]\nLCID=1041\n", "zh_CN", "en", "qkConfigINI", Int32(1041)),
    ("[config]\nLCID=0\n[other]\nLCID=1033\n", "zh_CN", "zh-Hans", "systemLocale", Int32(0)),
    ("[config]\nLCID=invalid\n", "zh_TW", "en", "systemLocale", nil),
    ("[another]\nLCID=2052\n", "en_GB", "en", "systemLocale", nil)
]) func officialLanguageUsesTheStoredLCIDOrStartupLocale(contents: String, localeID: String, language: String,
                                                            source: String, storedLCID: Int32?) {
    let value = OfficialAppLanguage.parse(contents, systemLocale: Locale(identifier: localeID))
    #expect(value.language.rawValue == language)
    #expect(value.source.rawValue == source)
    #expect(value.storedLCID == storedLCID)
}
