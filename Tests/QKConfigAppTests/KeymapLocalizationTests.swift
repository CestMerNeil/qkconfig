import Foundation
import QKCore
import Testing
@testable import QKConfigApp

@Test func chineseKeyPickerTranslatesEveryNamedAction() {
    let chinese = AppLanguage.simplifiedChinese.locale
    for group in KeyActionCatalog().groups {
        for entry in group.entries {
            let name = entry.name
            let label = ActionName.label(name, locale: chinese)
            if name.count == 1 || (name.first == "F" && Int(name.dropFirst()) != nil) {
                #expect(label == name)
            } else {
                #expect(label != name, "Missing Chinese action name for \(name)")
            }
        }
    }
}

@Test func actionNamesFollowAppLanguageAndKeepPhysicalLegends() {
    let chinese = AppLanguage.simplifiedChinese.locale
    let english = AppLanguage.english.locale
    #expect(ActionName.label("Next Track", locale: chinese) == "下一首")
    #expect(ActionName.label("Next Track", locale: english) == "Next Track")
    #expect(ActionName.label("Macro 16", locale: chinese) == "宏 16")
    #expect(ActionName.label("Macro 16", locale: english) == "Macro 16")
    #expect(ActionName.label("Previous LED Color", locale: chinese) == "上一个灯色")
    #expect(ActionName.keycap("Tab", label: "制表") == "Tab")
    #expect(ActionName.keycap("Left Shift", label: "左 ⇧") == "⇧")
    #expect(ActionName.label("0xFF", locale: chinese) == "0xFF")
}
