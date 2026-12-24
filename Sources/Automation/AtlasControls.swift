import SwiftUI

struct AtlasStrip: View {
    let rows: [ShortcutRow]
    let presets: Int

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 3) {
                ForEach(0..<presets, id: \.self) { index in
                    let row = rows[index]
                    VStack(spacing: 5) {
                        Text(row.name).font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1).minimumScaleFactor(0.88)
                        AtlasKeys(keys: row.keys)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(.black.opacity(0.13), in: RoundedRectangle(cornerRadius: 7))
                    .atlasDescription(row)
                }
            }
            HStack(spacing: 8) {
                ForEach(presets..<rows.count, id: \.self) { index in
                    let row = rows[index]
                    HStack(spacing: 4) {
                        Text(row.name.replacingOccurrences(of: " effort", with: ""))
                            .font(.system(size: 12, weight: .medium))
                        Spacer(minLength: 0)
                        if !row.detail.isEmpty {
                            Text("Standard ↔ fastest").foregroundStyle(Atlas.secondary)
                                .font(.system(size: 11))
                        }
                        AtlasKeys(keys: row.keys)
                    }
                    .frame(maxWidth: .infinity)
                    .atlasDescription(row)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 3)
            .frame(height: 23)
        }
        .padding(.horizontal, 10)
    }
}

struct AtlasDeck: View {
    let rows: [ShortcutRow]

    var body: some View {
        VStack(spacing: 5) {
            VStack(spacing: 4) {
                displayRow(0)
                displayRow(3)
            }
            .padding(5)
            .background(.black.opacity(0.43), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.07)))

            Grid(alignment: .leading, horizontalSpacing: 7, verticalSpacing: 0) {
                ForEach(6..<9, id: \.self) { index in
                    let row = rows[index]
                    GridRow {
                        Text(row.keys).foregroundStyle(Atlas.secondary)
                        Text(row.name).fontWeight(.medium)
                        Text(row.detail.replacingOccurrences(of: "Press for ", with: "↓ ")
                            .replacingOccurrences(of: "Press to ", with: "↓ "))
                            .foregroundStyle(Atlas.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .frame(height: 21)
                    .atlasDescription(row)
                }
            }
            .padding(.horizontal, 3)
            .font(.system(size: 11.5))

            HStack(spacing: 4) {
                ForEach(9..<12, id: \.self) { index in
                    let row = rows[index]
                    HStack(spacing: 4) {
                        Image(systemName: ["backward.end.fill", "speaker.slash.fill", "forward.end.fill"][index - 9])
                            .font(.system(size: 10))
                        Text(row.name.replacingOccurrences(of: " track", with: ""))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 22)
                    .background(.white.opacity(0.06), in: Capsule())
                    .atlasDescription(row)
                }
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.88)
        .padding(.horizontal, 10)
    }

    private func displayRow(_ start: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(start..<(start + 3), id: \.self) { index in
                let row = rows[index]
                let color = Atlas.modelColor(row.name)
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                Text(row.name)
                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                    .foregroundStyle(color)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background(shape.fill(color.opacity(0.13)))
                    .overlay(shape.strokeBorder(color.opacity(0.26)))
                    .atlasDescription(row)
            }
        }
    }
}
