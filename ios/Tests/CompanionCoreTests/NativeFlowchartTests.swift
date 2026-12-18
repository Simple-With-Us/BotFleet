import Foundation
import XCTest
@testable import CompanionCore

final class NativeFlowchartTests: XCTestCase {
    func testTopDownChainAndBranchesKeepStableNodesAndBoundaryPoints() throws {
        let source = """
        graph TB
            start["Choose workflow"]; start --> review[Review] --> ship
            start --> retry[Wait]
        """
        let diagram = try XCTUnwrap(NativeFlowchart(source: source))
        XCTAssertEqual(diagram, NativeFlowchart(source: source))
        XCTAssertEqual(diagram.nodes.map(\.label), ["Choose workflow", "Review", "ship", "Wait"])
        XCTAssertEqual(diagram.edges.count, 3)
        XCTAssertEqual(diagram.nodes[1].y, diagram.nodes[3].y)
        XCTAssertGreaterThan(diagram.nodes[3].x, diagram.nodes[1].x + diagram.nodes[1].width)
        XCTAssertGreaterThan(diagram.nodes[2].y, diagram.nodes[1].y)
        for (index, endpoints) in [(0, 1), (1, 2), (0, 3)].enumerated() {
            try checkEdge(diagram.edges[index], from: diagram.nodes[endpoints.0], to: diagram.nodes[endpoints.1], vertical: true)
        }
        XCTAssertTrue(diagram.accessibilityDescription.hasPrefix("This flowchart includes Choose workflow"))
        XCTAssertTrue(diagram.accessibilityDescription.contains(".\u{00A0} Choose workflow leads to Wait"))
    }

    func testLeftToRightSVGKeepsLabelCharactersAndUsesTheLayoutGeometry() throws {
        let diagram = try XCTUnwrap(NativeFlowchart(source: #"""
        flowchart LR; prep-step["  Café & \"茶\" [ok]  "]-->finish[Ship's turn]
        """#))
        XCTAssertEqual(diagram.nodes.map(\.label), ["  Café & \"茶\" [ok]  ", "Ship's turn"])
        try checkEdge(diagram.edges[0], from: diagram.nodes[0], to: diagram.nodes[1], vertical: false)
        let node = diagram.nodes[0]
        let points = diagram.edges[0].points.map { "\($0.x),\($0.y)" }.joined(separator: " ")
        XCTAssertTrue(diagram.svg.contains("viewBox=\"0 0 \(diagram.width) \(diagram.height)\""))
        XCTAssertTrue(diagram.svg.contains("<polyline points=\"\(points)\"/>"))
        XCTAssertTrue(diagram.svg.contains("<rect x=\"\(node.x)\" y=\"\(node.y)\" width=\"\(node.width)\" height=\"\(node.height)\" rx=\"9\""))
        XCTAssertTrue(diagram.svg.contains("  Café &amp; &quot;茶&quot; [ok]  </text>"))
        XCTAssertTrue(diagram.svg.contains("Ship&apos;s turn</text>"))
        let arrow = diagram.edges[0].arrowhead
        XCTAssertEqual(arrow.count, 3)
        XCTAssertEqual(arrow.first, diagram.edges[0].points.last)
        XCTAssertEqual(arrow[1].x, arrow[0].x - 8)
        XCTAssertEqual(diagram.svg.components(separatedBy: "<polygon ").count - 1, diagram.edges.count)
        XCTAssertFalse(diagram.svg.contains("marker-end="))
        for attribute in ["#F8FAFC", "#FFFFFF", "#334155", "#316A99", "#486C86", "font-size=\"14\""] {
            XCTAssertTrue(diagram.svg.contains(attribute))
        }
        XCTAssertFalse(diagram.svg.contains("<script"))
        XCTAssertFalse(diagram.svg.contains("href="))
    }

    func testEdgesThatSkipRanksGoAroundIntermediateNodesInBothDirections() throws {
        for direction in ["TD", "LR"] {
            let vertical = direction == "TD"
            let diagram = try XCTUnwrap(NativeFlowchart(source: "flowchart \(direction)\nA-->B-->C; A-->C"))
            let edge = diagram.edges[2]
            try checkEdge(edge, from: diagram.nodes[0], to: diagram.nodes[2], vertical: vertical)
            XCTAssertEqual(edge.points.count, 6)
            let intermediate = diagram.nodes[1]
            if vertical {
                XCTAssertGreaterThan(edge.points[2].x, intermediate.x + intermediate.width)
                XCTAssertEqual(edge.points[2].x, edge.points[3].x)
            } else {
                XCTAssertGreaterThan(edge.points[2].y, intermediate.y + intermediate.height)
                XCTAssertEqual(edge.points[2].y, edge.points[3].y)
            }
            for point in edge.points {
                XCTAssertTrue((0...diagram.width).contains(point.x))
                XCTAssertTrue((0...diagram.height).contains(point.y))
            }
        }
    }

    func testUnsupportedOrUnsafeInputFailsAsAWhole() {
        let invalid = [
            "sequenceDiagram\nA-->B",
            "flowchart RL\nA-->B",
            "flowchart TD\n",
            "flowchart TD\nA-->",
            "flowchart TD\nA[One]-->B\nA[Other]",
            "flowchart TD\nA-->B\nA-->B",
            "flowchart TD\nA-->B\nX-->Y-->X",
            "flowchart TD\nA-->A",
            "flowchart TD\nA-->B\nclick A \"https://example.test\"",
            "flowchart TD\nA-->B\n%%{init: {\"securityLevel\":\"loose\"}}%%",
            "---\nconfig: {}\n---\nflowchart TD\nA-->B",
            "flowchart TD\nA[<script>reported text</script>]-->B",
            "flowchart TD\nA[\"x<br/>y\"]",
            "flowchart TD\nA[\u{202E}spoof]",
            "flowchart TD\nA[\"unclosed]",
            "flowchart TD\nA--> |Yes| B",
            "flowchart TD\nA{Choice}-->B",
            "flowchart TD\nsubgraph S\nA-->B\nend",
        ]
        for source in invalid { XCTAssertNil(NativeFlowchart(source: source), source) }
    }

    func testSourceNodeLinkLabelAndDrawingBoundsFailClosed() throws {
        let oversized = String(repeating: " ", count: 8_193) + "flowchart TD\nA"
        XCTAssertNil(NativeFlowchart(source: oversized))
        let vertices = (0..<25).map { "N\($0)" }.joined(separator: "\n")
        XCTAssertNil(NativeFlowchart(source: "flowchart TD\n" + vertices))
        let links = (0..<7).flatMap { source in (0..<6).map { "A\(source)-->B\($0)" } }.joined(separator: "\n")
        XCTAssertNil(NativeFlowchart(source: "flowchart TD\n" + links))
        XCTAssertNil(NativeFlowchart(source: "flowchart TD\nA[" + String(repeating: "a", count: 73) + "]"))
        let long = (0..<12).map { "N\($0)[" + String(repeating: "a", count: 65) + "]" }.joined(separator: "-->")
        XCTAssertNil(NativeFlowchart(source: "flowchart LR\n" + long))
        let valid = try XCTUnwrap(NativeFlowchart(source: "flowchart TD\nA[Single node]"))
        XCTAssertEqual(valid.nodes.count, 1)
        XCTAssertTrue(valid.edges.isEmpty)
    }

    private func checkEdge(
        _ edge: NativeFlowchart.Edge, from: NativeFlowchart.Node, to: NativeFlowchart.Node, vertical: Bool
    ) throws {
        let first = try XCTUnwrap(edge.points.first)
        let last = try XCTUnwrap(edge.points.last)
        let beforeLast = try XCTUnwrap(edge.points.dropLast().last)
        if vertical {
            XCTAssertEqual(first.x, from.x + from.width / 2)
            XCTAssertEqual(first.y, from.y + from.height)
            XCTAssertEqual(last.x, to.x + to.width / 2)
            XCTAssertEqual(last.y, to.y)
            XCTAssertEqual(beforeLast.x, last.x)
            XCTAssertLessThan(beforeLast.y, last.y)
        } else {
            XCTAssertEqual(first.x, from.x + from.width)
            XCTAssertEqual(first.y, from.y + from.height / 2)
            XCTAssertEqual(last.x, to.x)
            XCTAssertEqual(last.y, to.y + to.height / 2)
            XCTAssertEqual(beforeLast.y, last.y)
            XCTAssertLessThan(beforeLast.x, last.x)
        }
        for (left, right) in zip(edge.points, edge.points.dropFirst()) {
            XCTAssertNotEqual(left, right)
            XCTAssertTrue(left.x == right.x || left.y == right.y)
        }
    }
}
