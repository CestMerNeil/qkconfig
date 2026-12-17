import Foundation

package struct OfficialAppLanguage: Encodable {
    enum Language: String, Encodable {
        case english = "en"
        case simplifiedChinese = "zh-Hans"
    }

    enum Source: String, Encodable {
        case qkConfigINI
        case systemLocale
    }

    let language: Language
    let source: Source
    let storedLCID: Int32?

    package static func read(from url: URL, systemLocale: Locale = .current) throws -> Self {
        let contents = try String(contentsOf: url, encoding: .utf8)
        return parse(contents, systemLocale: systemLocale)
    }

    package static func usesChinese(_ locale: Locale) -> Bool {
        locale.language.languageCode?.identifier == "zh" && locale.region?.identifier == "CN"
    }

    static func parse(_ contents: String, systemLocale: Locale) -> Self {
        var inConfig = false
        var lcid: Int32?
        for untrimmed in contents.drop(while: { $0 == "\u{feff}" }).split(whereSeparator: \.isNewline) {
            let line = untrimmed.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                let section = line.prefix { $0 != "]" }
                inConfig = section == "[config" && section.count < line.count
                continue
            }
            guard inConfig, let separator = line.firstIndex(of: "=") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces)
            guard key == "LCID" else { continue }
            let value = line[line.index(after: separator)...].prefix { $0 != ";" }
                .trimmingCharacters(in: .whitespaces)
            let unquoted = value.hasPrefix("\"") && value.hasSuffix("\"") ? String(value.dropFirst().dropLast()) : value
            lcid = Int32(unquoted, radix: 10)
        }
        if let lcid, lcid != 0 {
            return Self(language: lcid == 2052 ? .simplifiedChinese : .english, source: .qkConfigINI, storedLCID: lcid)
        }
        return Self(language: usesChinese(systemLocale) ? .simplifiedChinese : .english, source: .systemLocale, storedLCID: lcid)
    }
}
