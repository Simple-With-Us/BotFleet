import SwiftUI
import UniformTypeIdentifiers

/// The drawing and the exported file use the same immutable layout.
/// A code fence never reaches a browser or a script interpreter.
public struct NativeFlowchartPreview<Source: View>: View {
    private let chart: NativeFlowchart?
    private let source: Source
    @State private var document: SVGDocument?
    @State private var saving = false
    @State private var failed = false

    public init(code: String, @ViewBuilder source: () -> Source) {
        self.chart = NativeFlowchart(source: code)
        self.source = source()
    }

    public var body: some View {
        if let chart {
            VStack(alignment: .leading, spacing: 10) {
                ScrollView([.horizontal, .vertical]) {
                    drawing(chart)
                        .frame(width: chart.width, height: chart.height)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: min(340, chart.height))
                .background(Color(red: 248 / 255, green: 250 / 255, blue: 252 / 255))
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Flowchart")
                .accessibilityValue(Text(verbatim: chart.accessibilityDescription))

                Button {
                    document = SVGDocument(chart.svg)
                    saving = true
                } label: {
                    Label("Save SVG", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                DisclosureGroup("Show Source") { source }
                    .font(.callout)
            }
            .fileExporter(isPresented: $saving, document: document, contentType: .svg,
                          defaultFilename: "Flowchart.svg") { result in
                document = nil
                if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled { failed = true }
            }
            .alert("Couldn’t Save the Diagram", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            }
            .onDisappear {
                saving = false
                document = nil
            }
        } else {
            Text("No preview is available for this diagram.\u{00A0} You can still copy the Mermaid source.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            source
        }
    }

    private func drawing(_ chart: NativeFlowchart) -> some View {
        Canvas { context, _ in
            let connector = Color(red: 72 / 255, green: 108 / 255, blue: 134 / 255)
            for edge in chart.edges {
                let points = edge.points.map { CGPoint(x: $0.x, y: $0.y) }
                guard points.count > 1, let end = points.last else { continue }
                var path = Path()
                path.addLines(points)
                context.stroke(path, with: .color(connector), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                let previous = points[points.count - 2]
                let angle = atan2(end.y - previous.y, end.x - previous.x)
                let dx = cos(angle), dy = sin(angle)
                var arrow = Path()
                arrow.move(to: end)
                for side: CGFloat in [-4, 4] {
                    arrow.addLine(to: CGPoint(x: end.x - 8 * dx - side * dy, y: end.y - 8 * dy + side * dx))
                }
                arrow.closeSubpath()
                context.fill(arrow, with: .color(connector))
            }
            for node in chart.nodes {
                let box = CGRect(x: node.x, y: node.y, width: node.width, height: node.height)
                let path = Path(roundedRect: box, cornerRadius: 9)
                context.fill(path, with: .color(.white))
                context.stroke(path, with: .color(Color(red: 49 / 255, green: 106 / 255, blue: 153 / 255)), lineWidth: 2)
                let text = Text(verbatim: node.label).font(.system(size: 14, weight: .medium))
                    .foregroundColor(Color(red: 51 / 255, green: 65 / 255, blue: 85 / 255))
                context.draw(text, at: CGPoint(x: box.midX, y: box.midY), anchor: .center)
            }
        }
    }

    private struct SVGDocument: FileDocument {
        static var readableContentTypes: [UTType] { [.svg] }
        let bytes: Data
        init(_ content: String) { bytes = Data(content.utf8) }
        init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            FileWrapper(regularFileWithContents: bytes)
        }
    }
}
