import HailCore
import SwiftUI

extension View {
    @ViewBuilder
    func transcriptCodeFont(redesigned: Bool) -> some View {
        if redesigned {
            stationTranscriptFont(.footnote, style: .footnote) { $0.monospaced() }
        } else {
            modifier(TranscriptDetailFont(.code))
        }
    }
}

/// Soft wrap by default. Unwrapping restores horizontal scrolling for whitespace-sensitive code (#606).
struct CodeBlockView: View {
    let language: String?
    let code: String
    let redesigned: Bool
    @Environment(\.activeStationPalette) private var palette
    @State private var wraps = true

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Group {
                if wraps {
                    codeText.frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ScrollView(.horizontal) { codeText }
                        .scrollIndicators(.visible, axes: .horizontal)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(language.map { "\($0) code" } ?? "Code")
            .accessibilityValue(code)
            Button(wraps ? "Unwrap lines" : "Wrap lines") { wraps.toggle() }
                .font(.caption)
                .buttonStyle(.borderless)
        }
        .padding(8)
        .background(palette.map { AnyShapeStyle($0[.surface]) } ?? AnyShapeStyle(.quinary),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contextMenu {
            Button("Copy Code", systemImage: "doc.on.doc") { StationPlatform.copy(code) }
        }
    }

    private var codeText: some View {
        Text(verbatim: code)
            .transcriptCodeFont(redesigned: redesigned)
            .foregroundStyle(palette.map { AnyShapeStyle($0[.textPrimary]) } ?? AnyShapeStyle(.primary))
            .textSelection(.enabled)
            .fixedSize(horizontal: !wraps, vertical: true)
    }
}

/// A pipe table (#606): a grid where it fits, otherwise each row as "column: value" lines, so a narrow phone never
/// clips a column. Each row is one VoiceOver element that names its columns.
struct MarkdownTableView: View {
    let table: MarkdownTable
    let redesigned: Bool
    @Environment(\.activeStationPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                // Test the natural column widths before the grid has a chance to compress them.
                grid.fixedSize(horizontal: true, vertical: false)
                records
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if table.truncated {
                Text("Table shortened. Show Raw Text for all of it.")
                    .stationTranscriptFont(.caption2, style: .caption2, scaleWithAppearance: redesigned)
            }
        }
    }

    private var grid: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            GridRow {
                ForEach(Array(table.header.enumerated()), id: \.offset) { _, cell in
                    Text(ReplyMetadataView.styled(cell, palette: palette)).fontWeight(.semibold)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(palette.map { AnyShapeStyle($0[.textPrimary]) } ?? AnyShapeStyle(.primary))
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Divider()
            ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        Text(ReplyMetadataView.styled(cell, palette: palette))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var records: some View {
        let records = table.records
        return VStack(alignment: .leading, spacing: 8) {
            // The parser accepts header-only tables, and the record model omits empty cells.
            if records.allSatisfy(\.isEmpty) {
                ForEach(Array(table.header.enumerated()), id: \.offset) { _, cell in
                    Text(ReplyMetadataView.styled(cell, palette: palette)).fontWeight(.semibold)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            ForEach(Array(records.enumerated()), id: \.offset) { _, record in
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(record.enumerated()), id: \.offset) { _, pair in
                        Text(line(name: pair.name, value: pair.value))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// "Column: value", the column name bold; one string, so it wraps as one line of text.
    private func line(name: AttributedString, value: AttributedString) -> AttributedString {
        var named = name
        named.inlinePresentationIntent = .stronglyEmphasized
        return named + AttributedString(": ") + ReplyMetadataView.styled(value, palette: palette)
    }
}

#Preview("Reply details (#606)") {
    let source = """
        ## Build
        - **Status:** green, see [the pull request](https://example.com/pull/1)
        - File: `Sources/Example.swift`
          - nested note

        | Check | Result | Notes |
        | --- | --- | --- |
        | tests | passed | synthetic run |
        | lint | passed | |

        ```swift
        let reply = "synthetic"
        ```

        > a _quoted_ note
        <b>raw html stays text</b> ![chart](https://example.com/chart.png) [odd](javascript:void(0))
        """
    ScrollView {
        ReplyMetadataView(source: source, blocks: MessageMarkdown.blocks(source))
            .padding()
    }
}
