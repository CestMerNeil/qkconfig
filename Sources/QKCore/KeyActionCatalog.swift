package struct KeyActionCatalog: Encodable {
    package struct Entry: Encodable {
        package let selectionID: UInt16
        package let code: UInt8
        let action: KeyAction
        let hidUsagePage: UInt16?

        package var name: String { action.name }

        init(_ selectionID: UInt16) {
            self.selectionID = selectionID
            code = selectionID == 0x100 ? 0 : UInt8(selectionID)
            action = KeyAction(code)
            switch action.kind {
            case .system: hidUsagePage = 0x01
            case .keyboard, .modifier, .chord: hidUsagePage = 0x07
            case .consumer: hidUsagePage = 0x0c
            default: hidUsagePage = nil
            }
        }
    }

    package struct Group: Encodable {
        package enum Category: String, Encodable {
            case keyboard, media, layers, advanced, lightingAndScreen, macros
        }

        package let category: Category
        package let entries: [Entry]

        init(_ category: Category, _ individualIDs: [UInt16] = [], ranges: [ClosedRange<UInt16>] = []) {
            self.category = category
            entries = (individualIDs + ranges.flatMap { $0 }).sorted().map(Entry.init)
        }
    }

    package let groups: [Group]

    package static func name(for code: UInt8) -> String { KeyAction(code).name }

    package init() {
        // Choices from the original QK65V2 Mac client. The same ID can appear in different categories.
        groups = [
            Group(.keyboard, [0x65, 0xe6, 0x100], ranges: [0x03...0x31, 0x33...0x63, 0xa0...0xa7, 0xd0...0xe4]),
            Group(.media, [0xc7], ranges: [0xb0...0xb3, 0xb5...0xb7, 0xb9...0xba]),
            Group(.layers, ranges: [0xe5...0xe8, 0xea...0xed]),
            Group(.advanced, [0x02, 0x32, 0x64, 0xf0, 0xfd],
                  ranges: [0x68...0x73, 0x87...0x8b, 0x90...0x91, 0xa9...0xaa, 0xce...0xcf, 0xf4...0xf8, 0xfa...0xfb]),
            Group(.lightingAndScreen, [0x9d, 0x9f, 0xae], ranges: [0x92...0x98, 0xab...0xac, 0xfd...0xfe]),
            Group(.macros, ranges: [0x74...0x83])
        ]
    }
}
