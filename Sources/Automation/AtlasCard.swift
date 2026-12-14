import SwiftUI

enum Atlas {
    static let canvas = Color(white: 0.10)
    static let ink = Color(white: 0.95)
    static let secondary = Color(white: 0.73)
    static let blue = Color(red: 0.49, green: 0.78, blue: 1)
    static let violet = Color(red: 0.76, green: 0.65, blue: 1)
    static let apricot = Color(red: 1, green: 0.70, blue: 0.46)
    static let rose = Color(red: 1, green: 0.57, blue: 0.71)

    // Match the legends on the six physical displays.
    static func modelColor(_ name: String) -> Color {
        if name.contains("Astra") { return .cyan }
        if name.contains("Sol") { return .yellow }
        if name.contains("Fable") { return rose }
        if name.contains("Opus") { return violet }
        if name.contains("Neon") { return Color(red: 0.6, green: 0.93, blue: 0.43) }
        return apricot
    }
}

struct AtlasCard: View {
    let section: ShortcutSection
    let lanes: Int

    private var accent: Color {
        switch section.title {
        case "AI model": Atlas.violet
        case "AI effort": Color(red: 0.88, green: 0.62, blue: 1)
        case "AI speed": .yellow
        case "AJAZZ": Atlas.apricot
        case "Voice": Color(red: 0.42, green: 1, blue: 0.79)
        case "Apple Music": Atlas.rose
        case "Workflowy": Color(red: 0.58, green: 0.76, blue: 1)
        case "Foot pedals": Color(red: 0.72, green: 0.85, blue: 0.52)
        case "Date & time": .mint
        case "Form fills": Color(red: 0.96, green: 0.78, blue: 0.48)
        case "AI coding": Color(red: 0.53, green: 0.86, blue: 0.93)
        case "Commit messages": Atlas.apricot
        case "Symbols": Atlas.rose
        default: Atlas.blue
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: section.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 24, height: 24)
                    .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                Text(section.title).font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 2)
                Text("\(section.rows.count)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Atlas.secondary)
            }
            .frame(height: 39)
            .padding(.horizontal, 12)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            if section.title == "AJAZZ" && section.rows.count == 12 {
                AtlasDeck(rows: section.rows)
            } else if section.title == "AI effort" && section.rows.count == 6 {
                AtlasStrip(rows: section.rows, presets: 4)
            } else if section.title == "AI speed" && section.rows.count == 4 {
                AtlasStrip(rows: section.rows, presets: 3)
            } else {
                table
            }
        }
        .padding(.bottom, 8)
        .foregroundStyle(Atlas.ink)
        .background {
            shape.fill(Color(red: 0.138, green: 0.142, blue: 0.158))
                .overlay(shape.fill(LinearGradient(colors: [accent.opacity(0.065), .clear],
                                                   startPoint: .topLeading, endPoint: .init(x: 0.75, y: 0.52))))
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.15), .white.opacity(0.065)],
                                                          startPoint: .top, endPoint: .bottom)))
                .shadow(color: .black.opacity(0.17), radius: 4, y: 2)
        }
    }

    private var table: some View {
        let length = (section.rows.count + lanes - 1) / lanes
        return HStack(alignment: .top, spacing: 8) {
            ForEach(0..<lanes, id: \.self) { lane in
                let start = min(lane * length, section.rows.count)
                let end = min(start + length, section.rows.count)
                VStack(spacing: 0) {
                    ForEach(start..<end, id: \.self) { index in
                        let row = section.rows[index]
                        AtlasLine(section: section, row: row, accent: accent)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 6)
    }
}

private struct AtlasLine: View {
    let section: ShortcutSection
    let row: ShortcutRow
    let accent: Color
    @State private var hovered = false

    private static let icons: [String: NSImage] = {
        var result: [String: NSImage] = [:]
        for app in AppShortcut.all {
            if let id = app.identifier, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                result[app.name] = NSWorkspace.shared.icon(forFile: url.path)
            }
        }
        return result
    }()

    private var height: CGFloat {
        switch section.title {
        case "App switching": 24.5
        case "AI model": 26
        case "Foot pedals": 34
        case "Date & time", "AI coding": 27.5
        default: 25
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            if section.topic == .snippets {
                snippet
            } else {
                command
            }
        }
        .font(.system(size: 12.5, weight: .medium))
        .lineLimit(1)
        .frame(height: height)
        .padding(.horizontal, 7)
        .background(hovered ? .white.opacity(0.075) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .atlasDescription(row, includeDetail: section.title != "Form fills")
    }

    @ViewBuilder private var snippet: some View {
        Text(verbatim: row.keys)
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .foregroundStyle(accent)
            .frame(minWidth: triggerWidth, alignment: .leading)
            .fixedSize()
        Text(verbatim: row.name).minimumScaleFactor(0.86).allowsTightening(true)
            .frame(maxWidth: .infinity, alignment: .leading)
        if section.title == "Date & time" {
            Text(verbatim: row.detail.trimmingCharacters(in: .whitespaces))
                .font(.system(size: 11.5).monospacedDigit())
                .fontWidth(row.detail.count > 18 ? .condensed : .standard)
                .layoutPriority(1)
                .foregroundStyle(Atlas.secondary)
                .minimumScaleFactor(0.86)
                .allowsTightening(true)
        } else if section.title == "Commit messages" || section.title == "Symbols" {
            let expansion = row.detail.trimmingCharacters(in: .whitespaces)
            Text(verbatim: expansion)
                .font(.system(size: expansion.count > 4 ? 11 : 15))
                .foregroundStyle(Atlas.secondary)
                .minimumScaleFactor(0.85)
        }
    }

    private var triggerWidth: CGFloat {
        let maxChars = section.rows.map { $0.keys.count }.max() ?? 0
        return CGFloat(min(10, maxChars)) * 7.5
    }

    @ViewBuilder private var command: some View {
        switch section.title {
        case "App switching":
            if let icon = Self.icons[row.name] {
                Image(nsImage: icon).resizable().frame(width: 21, height: 21)
            } else {
                Image(systemName: "app.dashed").foregroundStyle(Atlas.secondary).frame(width: 21)
            }
            Text(row.name)
            if row.detail == "Switch back" {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 10, weight: .bold))
                    .foregroundStyle(accent)
            }
            Spacer(minLength: 0)
            if row.detail == "Not installed" {
                Text(row.detail).font(.caption).foregroundStyle(Atlas.secondary)
            }
        case "AI model":
            Circle().fill(Atlas.modelColor(row.name)).frame(width: 7, height: 7)
                .padding(.horizontal, 3)
            Text(row.name)
            if !row.detail.isEmpty {
                Text(row.detail).font(.system(size: 10, weight: .bold)).foregroundStyle(.yellow)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.yellow.opacity(0.1), in: Capsule())
            }
            Spacer(minLength: 0)
        case "Foot pedals":
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name)
                Text(row.detail).foregroundStyle(Atlas.secondary).font(.system(size: 11.5))
            }
            Spacer(minLength: 0)
        default:
            Text(row.name)
            Spacer(minLength: 0)
            if !row.detail.isEmpty {
                Text(row.detail).foregroundStyle(Atlas.secondary).font(.system(size: 12))
            }
        }
        AtlasKeys(keys: row.keys)
    }
}

struct AtlasKeys: View {
    let keys: String

    var body: some View {
        let modifiers = keys.prefix { "⌥⌃⇧⌘".contains($0) }
        HStack(spacing: 3) {
            if !modifiers.isEmpty {
                cap(String(modifiers), modifier: true)
            }
            cap(String(keys.dropFirst(modifiers.count)), modifier: false)
        }
        .fixedSize()
    }

    private func cap(_ label: String, modifier: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return Text(verbatim: label)
            .font(.system(size: modifier ? 13 : 12, weight: .semibold, design: .rounded))
            .tracking(label.count > 1 && modifier ? 1 : 0)
            .foregroundStyle(modifier ? Color(white: 0.84) : Atlas.ink)
            .padding(.horizontal, 4)
            .frame(minWidth: 21, minHeight: 19)
            .background {
                shape.fill(LinearGradient(colors: [.white.opacity(0.125), .white.opacity(0.065)],
                                          startPoint: .top, endPoint: .bottom))
                    .overlay(shape.strokeBorder(.white.opacity(0.13), lineWidth: 0.7))
                    .shadow(color: .black.opacity(0.5), radius: 0.6, y: 1)
            }
    }
}

extension View {
    func atlasDescription(_ row: ShortcutRow, includeDetail: Bool = true) -> some View {
        let parts = [row.name, row.keys, includeDetail ? row.detail : ""].filter { !$0.isEmpty }
        return accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: parts.joined(separator: ", ")))
            .help(Text(verbatim: parts.joined(separator: "  ·  ")))
    }
}
