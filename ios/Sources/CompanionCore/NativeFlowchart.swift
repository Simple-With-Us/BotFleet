import Foundation

/// A small, inert subset of Mermaid flowcharts. A nil result leaves the
/// original fence available in the transcript.
public struct NativeFlowchart: Equatable, Sendable {
    public struct Point: Equatable, Sendable {
        public let x: Double
        public let y: Double
    }

    public struct Node: Equatable, Sendable {
        public let label: String
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double
    }

    public struct Edge: Equatable, Sendable {
        /// Ordered from the source boundary to the target boundary.
        public let points: [Point]

        /// Explicit polygons also work in viewers that ignore SVG markers.
        var arrowhead: [Point] {
            guard points.count > 1, let tip = points.last else { return [] }
            let previous = points[points.count - 2]
            if previous.x == tip.x {
                let y = tip.y + (previous.y < tip.y ? -8 : 8)
                return [tip, Point(x: tip.x - 4, y: y), Point(x: tip.x + 4, y: y)]
            }
            let x = tip.x + (previous.x < tip.x ? -8 : 8)
            return [tip, Point(x: x, y: tip.y - 4), Point(x: x, y: tip.y + 4)]
        }
    }

    public let width: Double
    public let height: Double
    public let nodes: [Node]
    public let edges: [Edge]
    public let accessibilityDescription: String

    public init?(source: String) {
        guard source.utf8.count <= 8_192 else { return nil }
        var parser = Parser(source)
        guard let (graph, direction) = parser.parse(),
              let layout = Layout(graph: graph, direction: direction) else { return nil }
        width = layout.width
        height = layout.height
        nodes = layout.nodes
        edges = layout.edges
        let names = layout.nodes.map(\.label)
        let relationships = graph.links.map { "\(names[$0.from]) leads to \(names[$0.to])" }
        accessibilityDescription = (["This flowchart includes " + names.joined(separator: ", ")] + relationships)
            .joined(separator: ".\u{00A0} ") + "."
    }

    public var svg: String {
        var lines = [
            """
            <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="\(height)" viewBox="0 0 \(width) \(height)" role="img" aria-labelledby="flowchart-title flowchart-description">
            """,
            "<title id=\"flowchart-title\">Flowchart</title>",
            "<desc id=\"flowchart-description\">\(Self.xml(accessibilityDescription))</desc>",
            "<rect width=\"\(width)\" height=\"\(height)\" fill=\"#F8FAFC\"/>",
            """
            <g fill="none" stroke="#486C86" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            """,
        ]
        lines += edges.map { edge in
            let points = edge.points.map { "\($0.x),\($0.y)" }.joined(separator: " ")
            return "<polyline points=\"\(points)\"/>"
        }
        lines.append("</g>")
        for edge in edges {
            let points = edge.arrowhead.map { "\($0.x),\($0.y)" }.joined(separator: " ")
            lines.append("<polygon points=\"\(points)\" fill=\"#486C86\"/>")
        }
        for node in nodes {
            lines.append("""
            <rect x="\(node.x)" y="\(node.y)" width="\(node.width)" height="\(node.height)" rx="9" fill="#FFFFFF" stroke="#316A99" stroke-width="2"/>
            """)
            lines.append("""
            <text x="\(node.x + node.width / 2)" y="\(node.y + node.height / 2)" font-family="system-ui, sans-serif" font-size="14" fill="#334155" text-anchor="middle" dominant-baseline="central" xml:space="preserve">\(Self.xml(node.label))</text>
            """)
        }
        lines.append("</svg>")
        return lines.joined(separator: "\n")
    }

    private static func xml(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

private extension NativeFlowchart {
    enum Direction: String {
        case down = "TD", topBottom = "TB", right = "LR"
        var vertical: Bool { self != .right }
    }

    struct Link: Hashable {
        let from: Int
        let to: Int
    }

    struct Graph {
        struct Vertex {
            let id: String
            var label: String?

            var name: String { label ?? id }
        }

        private(set) var nodes: [Vertex] = []
        private(set) var links: [Link] = []
        private var indices: [String: Int] = [:]
        private var seenLinks = Set<Link>()

        mutating func vertex(_ id: String, label: String?) -> Int? {
            if let index = indices[id] {
                if let label {
                    if let previous = nodes[index].label, !previous.utf8.elementsEqual(label.utf8) { return nil }
                    nodes[index].label = label
                }
                return index
            }
            guard nodes.count < 24 else { return nil }
            let index = nodes.count
            indices[id] = index
            nodes.append(Vertex(id: id, label: label))
            return index
        }

        mutating func connect(_ from: Int, to: Int) -> Bool {
            let link = Link(from: from, to: to)
            guard from != to, links.count < 36, seenLinks.insert(link).inserted else { return false }
            links.append(link)
            return true
        }

        /// Longest distance from a root. Each link advances at least one rank.
        func ranks() -> [Int]? {
            var outgoing = Array(repeating: [Int](), count: nodes.count)
            var incoming = Array(repeating: 0, count: nodes.count)
            for link in links {
                outgoing[link.from].append(link.to)
                incoming[link.to] += 1
            }
            var ready = incoming.indices.filter { incoming[$0] == 0 }
            var index = 0
            var ranks = Array(repeating: 0, count: nodes.count)
            while index < ready.count {
                let source = ready[index]
                index += 1
                for destination in outgoing[source] {
                    ranks[destination] = max(ranks[destination], ranks[source] + 1)
                    incoming[destination] -= 1
                    if incoming[destination] == 0 { ready.append(destination) }
                }
            }
            return ready.count == nodes.count ? ranks : nil
        }
    }

    struct Parser {
        private static let reserved: Set<String> = [
            "graph", "flowchart", "subgraph", "end", "direction", "click", "href", "callback",
            "style", "linkstyle", "class", "classdef", "accdescr", "acctitle",
        ]
        private var remaining: ArraySlice<Unicode.Scalar>

        init(_ text: String) {
            remaining = Array(text.unicodeScalars)[...]
        }

        mutating func parse() -> (Graph, Direction)? {
            remaining = remaining.drop(while: { Self.isSpace($0) || $0 == "\r" || $0 == "\n" })
            guard let header = identifier(), header == "flowchart" || header == "graph",
                  skipSpace(), let word = identifier(), let direction = Direction(rawValue: word),
                  boundary() else { return nil }
            var graph = Graph()
            var statements = 0
            while !remaining.isEmpty {
                statements += 1
                guard statements <= 72, var source = vertex(in: &graph) else { return nil }
                while take("-->") {
                    guard let next = vertex(in: &graph), graph.connect(source, to: next) else { return nil }
                    source = next
                }
                guard remaining.isEmpty || boundary() else { return nil }
            }
            return graph.nodes.isEmpty ? nil : (graph, direction)
        }

        private mutating func vertex(in graph: inout Graph) -> Int? {
            _ = skipSpace()
            guard let id = identifier(), !Self.reserved.contains(id.lowercased()) else { return nil }
            _ = skipSpace()
            var label: String?
            if take("[") {
                guard let text = parseLabel(), take("]") else { return nil }
                label = text
                _ = skipSpace()
            }
            return graph.vertex(id, label: label)
        }

        private mutating func parseLabel() -> String? {
            _ = skipSpace()
            let quoted = take("\"")
            let end: Unicode.Scalar = quoted ? "\"" : "]"
            var label = String.UnicodeScalarView()
            while let next = remaining.first, next != end {
                remaining.removeFirst()
                if quoted, next == "\\", let escaped = remaining.first, escaped == "\"" || escaped == "\\" {
                    label.append(escaped)
                    remaining.removeFirst()
                } else {
                    guard Self.safeLabelScalar(next), quoted || (next != "[" && next != "\"") else { return nil }
                    label.append(next)
                }
            }
            if quoted {
                guard take("\"") else { return nil }
                _ = skipSpace()
            }
            let raw = String(label)
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            let text = quoted ? raw : trimmed
            guard !trimmed.isEmpty, text.utf8.count <= 256, text.count <= 72 else { return nil }
            return text
        }

        private mutating func identifier() -> String? {
            guard let first = remaining.first, Self.isIDScalar(first) else { return nil }
            let start = remaining
            while let next = remaining.first {
                if !Self.isIDScalar(next), !(next == "-" && remaining.dropFirst().first.map(Self.isIDScalar) == true) {
                    break
                }
                remaining.removeFirst()
                if remaining.startIndex - start.startIndex > 48 { return nil }
            }
            return String(String.UnicodeScalarView(start[..<remaining.startIndex]))
        }

        private mutating func take(_ literal: String) -> Bool {
            guard remaining.starts(with: literal.unicodeScalars) else { return false }
            remaining.removeFirst(literal.unicodeScalars.count)
            return true
        }

        private mutating func skipSpace() -> Bool {
            let start = remaining.startIndex
            remaining = remaining.drop(while: Self.isSpace)
            return start != remaining.startIndex
        }

        private mutating func boundary() -> Bool {
            _ = skipSpace()
            guard let first = remaining.first, first == "\n" || first == "\r" || first == ";" else { return false }
            remaining = remaining.drop(while: { Self.isSpace($0) || $0 == "\n" || $0 == "\r" || $0 == ";" })
            return true
        }

        private static func isSpace(_ scalar: Unicode.Scalar) -> Bool { scalar == " " || scalar == "\t" }

        private static func isIDScalar(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 48...57, 65...90, 95, 97...122: return true
            default: return false
            }
        }

        private static func safeLabelScalar(_ scalar: Unicode.Scalar) -> Bool {
            guard scalar != "<", scalar != ">", scalar != "`", (scalar.value & 0xFFFF) < 0xFFFE else { return false }
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return false
            case .format: return scalar.value == 0x200C || scalar.value == 0x200D
            default: return true
            }
        }
    }

    struct Layout {
        let width: Double
        let height: Double
        let nodes: [Node]
        let edges: [Edge]

        init?(graph: Graph, direction: Direction) {
            guard let ranks = graph.ranks(), let lastRank = ranks.max() else { return nil }
            let labels = graph.nodes.map(\.name)
            let widths = labels.map { label in
                max(104, 32 + label.reduce(0.0) { $0 + ($1.isASCII ? 12 : 17) })
            }
            let nodeHeight = 44.0
            let padding = 22.0
            let gap = 48.0
            let spacing = 26.0
            let vertical = direction.vertical
            let majorSizes = vertical ? Array(repeating: nodeHeight, count: widths.count) : widths
            let minorSizes = vertical ? widths : Array(repeating: nodeHeight, count: widths.count)
            let layers = (0...lastRank).map { rank in ranks.indices.filter { ranks[$0] == rank } }
            let totals = layers.map { layer in
                layer.reduce(0.0) { $0 + minorSizes[$1] } + Double(max(0, layer.count - 1)) * spacing
            }
            let widest = totals.max() ?? 0

            func point(_ major: Double, _ minor: Double) -> Point {
                vertical ? Point(x: minor, y: major) : Point(x: major, y: minor)
            }
            var geometry = Array(repeating: Point(x: 0, y: 0), count: widths.count)
            var starts: [Double] = []
            var ends: [Double] = []
            var major = padding
            for (rank, layer) in layers.enumerated() {
                let size = layer.map { majorSizes[$0] }.max() ?? 0
                var minor = padding + (widest - totals[rank]) / 2
                for index in layer {
                    geometry[index] = point(major + (size - majorSizes[index]) / 2, minor)
                    minor += minorSizes[index] + spacing
                }
                starts.append(major)
                ends.append(major + size)
                major += size + gap
            }
            nodes = geometry.indices.map { index in
                Node(label: labels[index], x: geometry[index].x, y: geometry[index].y, width: widths[index], height: nodeHeight)
            }

            // Edges crossing intervening ranks stay in a gutter outside the nodes.
            var gutter = padding + widest
            edges = graph.links.map { link in
                let source = geometry[link.from]
                let target = geometry[link.to]
                let fromAxis = (vertical ? source.y : source.x) + majorSizes[link.from]
                let toAxis = vertical ? target.y : target.x
                let fromCenter = (vertical ? source.x : source.y) + minorSizes[link.from] / 2
                let toCenter = (vertical ? target.x : target.y) + minorSizes[link.to] / 2
                let fromRank = ranks[link.from]
                let toRank = ranks[link.to]
                let start = point(fromAxis, fromCenter)
                let end = point(toAxis, toCenter)
                if toRank > fromRank + 1 {
                    gutter += 14
                    let exit = ends[fromRank] + gap / 3
                    let entry = starts[toRank] - gap / 3
                    return Edge(points: [start, point(exit, fromCenter), point(exit, gutter),
                                         point(entry, gutter), point(entry, toCenter), end])
                }
                guard fromCenter != toCenter else { return Edge(points: [start, end]) }
                let middle = (ends[fromRank] + starts[toRank]) / 2
                return Edge(points: [start, point(middle, fromCenter), point(middle, toCenter), end])
            }

            let size = point(major - gap + padding, gutter + padding)
            guard size.x <= 4_096, size.y <= 4_096 else { return nil }
            width = size.x
            height = size.y
        }
    }
}
