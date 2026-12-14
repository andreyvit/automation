import SwiftUI

struct ShortcutView: View {
    private let sections = ShortcutCatalog.sections
    @State private var search = ""
    @State private var topic: String?

    private var matches: [ShortcutSection] {
        let words = search.split(whereSeparator: { $0.isWhitespace })
        return sections.compactMap { section in
            guard topic == nil || topic == section.title else { return nil }
            let rows = section.rows.filter { row in
                let text = [section.title, row.name, row.keys, row.detail].joined(separator: " ")
                return words.allSatisfy { text.localizedStandardContains(String($0)) }
            }
            guard !rows.isEmpty else { return nil }
            return ShortcutSection(title: section.title, icon: section.icon, rows: rows)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Shortcuts").font(.title2.bold())
                Picker("Topic", selection: $topic) {
                    Text("All topics").tag(String?.none)
                    ForEach(sections, id: \.title) { section in
                        Text(section.title).tag(Optional(section.title))
                    }
                }
                .labelsHidden()
                .fixedSize()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search shortcuts", text: $search).textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") { search = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
            }
            .padding(16)
            Divider()
            let results = matches
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(results, id: \.title) { section in
                        VStack(alignment: .leading, spacing: 6) {
                            Label(section.title, systemImage: section.icon)
                                .font(.headline).foregroundStyle(.tint)
                                .accessibilityAddTraits(.isHeader)
                            VStack(spacing: 0) {
                                ForEach(section.rows.indices, id: \.self) { index in
                                    if index > 0 { Divider().padding(.leading, 12) }
                                    shortcut(section.rows[index])
                                }
                            }
                            .background(.background, in: RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.quaternary))
                        }
                    }
                }
                .padding(16)
            }
            .id([topic ?? "", search])
            .overlay {
                if results.isEmpty {
                    ContentUnavailableView {
                        Label("No matching shortcuts", systemImage: "magnifyingglass")
                    } actions: {
                        Button("Show all shortcuts") {
                            topic = nil
                            search = ""
                        }
                    }
                }
            }
        }
    }

    private func shortcut(_ row: ShortcutRow) -> some View {
        HStack(spacing: 10) {
            Text(row.name)
            Spacer(minLength: 0)
            if !row.detail.isEmpty {
                Text(row.detail).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
            if !row.keys.isEmpty {
                Text(row.keys)
                    .font(.system(.body, design: .rounded, weight: .semibold))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                    .layoutPriority(1)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }
}
