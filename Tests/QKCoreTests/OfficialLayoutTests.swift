import Foundation
import Testing
@testable import QKCore

@Test func officialLayoutPreservesLayerPlaceholdersAndMacroRecordOrder() throws {
    let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <layout value="0">
          <keyitems>
            <item key_value="74" layoutkeydesc="示例 &amp; A" layoutkeyvalue="30" fnlayer="0"/>
            <item fnlayer="3" key_value="4" layoutkeyvalue="256" layoutkeydesc=""/>
          </keyitems>
          <macro macroid="1">
            <item type="1" desc="65" value="4"/>
            <item type="2" desc="" value="-1"/>
          </macro>
          <macro macroid="16"/>
        </layout>
        """
    let layout = try OfficialLayout.inspect(Data(xml.utf8))
    #expect(layout.layoutValue == "0")
    #expect(layout.keys.map(\.layer) == [0, 3])
    #expect(layout.keys.map(\.keyValue) == [74, 4])
    #expect(layout.keys.map(\.layoutKeyValue) == [30, 256])
    #expect(layout.keys.map(\.layoutKeyDescription) == ["示例 & A", ""])
    #expect(layout.macros.map(\.id) == [1, 16])
    let records = try #require(layout.macros.first?.records)
    #expect(records.map(\.type) == [1, 2])
    #expect(records.map(\.description) == ["65", ""])
    #expect(records.map(\.value) == [4, -1])
}

@Test func officialLayoutRejectsAmbiguousOrUnsupportedXML() {
    let row = #"<item key_value="4" fnlayer="0" layoutkeyvalue="7" layoutkeydesc=""/>"#
    for xml in [
        "<layout><keyitems>\(row)\(row)</keyitems></layout>",
        "<layout><keyitems>\(row.replacingOccurrences(of: "fnlayer=\"0\"", with: "fnlayer=\"4\""))</keyitems></layout>",
        #"<layout><keyitems/><macro macroid="1"/><macro macroid="1"/></layout>"#,
        #"<layout><keyitems/><macro macroid="17"/></layout>"#,
        "<!DOCTYPE layout><layout><keyitems/></layout>",
        "<layout><keyitems><item/></keyitems></layout>",
        "<layout><keyitems></layout>",
        "<config><keyitems/></config>"
    ] {
        #expect(throws: QKError.self) { try OfficialLayout.inspect(Data(xml.utf8)) }
    }
}

@Test func savedKeymapProfileCarriesOnlyTheEditedLayerAndKeepsMacros() throws {
    let keys = KeymapBank.allCases.flatMap { layer in
        KeymapPosition.positions(for: .ansi116).map { position in
            OfficialLayoutKey(keyValue: UInt32(position.base), layer: layer.rawValue,
                              layoutKeyValue: Int32(position.base), layoutKeyDescription: position.name)
        }
    }
    let macro = OfficialLayoutMacro(id: 2, records: [
        .init(description: "原有宏", type: 2, value: 4)
    ])
    let source = OfficialLayout(layoutValue: "0", keys: keys, macros: [macro])
    let profile = try KeymapProfile(xml: source.xmlData())
    let layout = try profile.physicalLayout(layoutValue: 0)
    let home = try #require(layout.keys.first { $0.positionCode == 0x4a })
    let layerZero = try #require(home.assignments.first { $0.layer == 0 })
    let layerOne = try #require(home.assignments.first { $0.layer == 1 })
    var draft = KeymapDraft()

    draft.assign(0xb5, to: home, assignment: layerZero)
    #expect(draft.code(for: home, assignment: layerZero) == 0xb5)
    #expect(draft.code(for: home, assignment: layerOne) == 0x4a)
    let saved = try profile.xml(layoutValue: 0, draft: draft)
    let reopened = try OfficialLayout.inspect(saved)
    #expect(reopened.macros == [macro])
    #expect(reopened.keys.count == 272)
    #expect(zip(reopened.keys, keys).compactMap { $0 == $1 ? nil : $0 }.map(\.layoutKeyValue) == [0xb5])

    draft.undo()
    #expect(draft.count == 0)
    #expect(try profile.xml(layoutValue: 0, draft: draft) == source.xmlData())

    let loaded = try KeymapProfile(xml: saved)
    let loadedHome = try #require(loaded.physicalLayout(layoutValue: 0).keys.first { $0.positionCode == 0x4a })
    #expect(loadedHome.assignments.map(\.code) == [0xb5, 0x4a, 0x4a, 0x4a])
}
