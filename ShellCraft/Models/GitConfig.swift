import Foundation

struct GitConfig: Identifiable, Hashable {
    let id: UUID
    var sections: [GitConfigSection]

    init(id: UUID = UUID(), sections: [GitConfigSection] = []) {
        self.id = id
        self.sections = sections
    }

    func value(section: String, subsection: String? = nil, key: String) -> String? {
        sections.reversed().filter { $0.name.lowercased() == section.lowercased() && $0.subsection == subsection }
            .flatMap { $0.entries.reversed() }.first { $0.key.lowercased() == key.lowercased() }?.value
    }

    mutating func setValue(section: String, subsection: String? = nil, key: String, value: String) {
        let matchingSections = sections.indices.filter { sections[$0].name.lowercased() == section.lowercased() && sections[$0].subsection == subsection }
        for sectionIndex in matchingSections.reversed() {
            if let entryIndex = sections[sectionIndex].entries.lastIndex(where: { $0.key.lowercased() == key.lowercased() }) {
                sections[sectionIndex].entries[entryIndex].value = value
                sections[sectionIndex].entries[entryIndex].isImplicit = false
                return
            }
        }
        if let sectionIndex = matchingSections.last {
            sections[sectionIndex].entries.append(GitConfigEntry(key: key, value: value))
        } else {
            var newSection = GitConfigSection(name: section, subsection: subsection)
            newSection.entries.append(GitConfigEntry(key: key, value: value))
            sections.append(newSection)
        }
    }
}

struct GitConfigSection: Identifiable, Hashable {
    let id: UUID
    var name: String
    var subsection: String?
    var entries: [GitConfigEntry]

    init(id: UUID = UUID(), name: String, subsection: String? = nil, entries: [GitConfigEntry] = []) {
        self.id = id
        self.name = name
        self.subsection = subsection
        self.entries = entries
    }

    var displayName: String {
        if let subsection {
            "[\(name) \"\(subsection)\"]"
        } else {
            "[\(name)]"
        }
    }
}

struct GitConfigEntry: Identifiable, Hashable {
    let id: UUID
    var key: String
    var value: String {
        didSet { isImplicit = false }
    }
    var isImplicit: Bool

    init(id: UUID = UUID(), key: String, value: String, isImplicit: Bool = false) {
        self.id = id
        self.key = key
        self.value = value
        self.isImplicit = isImplicit
    }
}
