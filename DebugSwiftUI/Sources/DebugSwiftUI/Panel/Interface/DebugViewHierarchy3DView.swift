import Foundation
import SwiftUI

/// The foreground window taken apart into layers: one rectangle per element, pushed back by how
/// deep it sits in the view tree. Drag to turn the stack, use the slider to pull the layers apart,
/// tap a layer to read about it. The same SwiftUI draws it on iOS and Android, from the tree that
/// `app.ui.tree` returns, with plain offsets and scales so no 3D transform is needed.
struct DebugViewHierarchy3DView: View {
    static let maxLayers = 600
    static let maxAngle = 1.3
    static let dragScale = 150.0

    @State var tree: DebugViewTree? = nil
    @State var failure = ""
    @State var yaw = -0.6
    @State var pitch = 0.35
    @State var baseYaw = -0.6
    @State var basePitch = 0.35
    @State var spread = 0.6
    @State var selectedID: String? = nil

    /// Every shown element in tree order, which the previous and next buttons walk.
    var rows: [DebugViewRow] {
        guard let tree else { return [] }
        return DebugViewRows.flatten(tree.root, collapsed: [], hidingInvisible: true)
            .filter { $0.node.width > 0 && $0.node.height > 0 }
    }

    /// The layers, back to front, shallow first. When the screen has more than `maxLayers`, the
    /// deepest ones are left out.
    func layers(_ rows: [DebugViewRow]) -> [DebugViewRow] {
        let ordered = rows.enumerated().sorted { lhs, rhs in
            if lhs.element.depth != rhs.element.depth { return lhs.element.depth < rhs.element.depth }
            return lhs.offset < rhs.offset
        }
        return ordered.prefix(Self.maxLayers).map { $0.element }
    }

    var body: some View {
        let all = rows
        let shown = layers(all)
        let selected = all.first { $0.id == selectedID }
        VStack(spacing: 0) {
            canvas(shown, selected: selected)
            controls
            DebugView3DDetails(
                row: selected,
                tree: tree,
                select: { selectedID = $0 },
                rows: all,
            )
        }
        .navigationTitle("3D View Hierarchy")
        .onAppear { if tree == nil { load() } }
    }

    func canvas(_ shown: [DebugViewRow], selected: DebugViewRow?) -> some View {
        GeometryReader { proxy in
            let projection = DebugLayerProjection(
                canvasWidth: proxy.size.width,
                canvasHeight: proxy.size.height,
                windowWidth: Double(tree?.windowWidth ?? 1),
                windowHeight: Double(tree?.windowHeight ?? 1),
                maxDepth: shown.map { $0.depth }.max() ?? 0,
                yaw: yaw,
                pitch: pitch,
                spread: spread,
            )
            ZStack {
                ForEach(shown.filter { $0.id != selectedID }) { row in
                    DebugLayerRect(
                        row: row,
                        frame: projection.frame(of: row),
                        isSelected: false,
                        select: { selectedID = row.id },
                    )
                }
                if let selected {
                    DebugLayerRect(
                        row: selected,
                        frame: projection.frame(of: selected),
                        isSelected: true,
                        select: { selectedID = selected.id },
                    )
                }
                if !failure.isEmpty {
                    Text(verbatim: failure).foregroundColor(Color.red).padding()
                } else if tree == nil {
                    Text(verbatim: "Loading the view tree...").foregroundColor(Color.secondary)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
            .gesture(
                DragGesture()
                    .onChanged { value in
                        yaw = Self.clamp(baseYaw + Double(value.translation.width) / Self.dragScale)
                        pitch = Self.clamp(basePitch - Double(value.translation.height) / Self.dragScale)
                    }
                    .onEnded { _ in
                        baseYaw = yaw
                        basePitch = pitch
                    },
            )
        }
        .frame(minHeight: 240, maxHeight: .infinity)
    }

    var controls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: "Spread").font(.caption).foregroundColor(Color.secondary)
                Slider(value: $spread, in: 0.0...1.0)
            }
            HStack {
                Button("Reset view") {
                    yaw = -0.6
                    pitch = 0.35
                    baseYaw = yaw
                    basePitch = pitch
                    spread = 0.6
                }
                Spacer()
                Button("Flat") {
                    yaw = 0.0
                    pitch = 0.0
                    baseYaw = 0.0
                    basePitch = 0.0
                }
                Spacer()
                Button("Refresh") { load() }
            }
            .font(.footnote)
            if let tree, tree.truncated {
                Text(verbatim: "Large screen: the tree stops at 2500 elements.")
                    .font(.caption2)
                    .foregroundColor(Color.orange)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    static func clamp(_ angle: Double) -> Double {
        min(max(angle, -maxAngle), maxAngle)
    }

    func load() {
        switch DebugViewTree.load() {
        case let .success(value):
            tree = value
            failure = ""
            if let selectedID, !rows.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
        case let .failure(error):
            failure = error.message
        }
    }
}

/// Where a layer lands for the current turn of the stack, in the canvas's own points. The stack
/// is turned by `yaw` around the vertical axis and `pitch` around the horizontal one and seen
/// from the front without perspective: depth moves a layer sideways and up or down, and the turn
/// narrows it.
struct DebugLayerProjection {
    let canvasWidth: Double
    let canvasHeight: Double
    let windowWidth: Double
    let windowHeight: Double
    let maxDepth: Int
    let yaw: Double
    let pitch: Double
    let spread: Double

    struct Frame {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    /// Points on the canvas for one window point; the window fills 60% of the canvas so the
    /// spread has room.
    var scale: Double {
        min(canvasWidth * 0.6 / max(windowWidth, 1), canvasHeight * 0.6 / max(windowHeight, 1))
    }

    /// How far back the deepest layer sits.
    var depthSpan: Double { spread * min(canvasWidth, canvasHeight) * 0.7 }

    func frame(of row: DebugViewRow) -> Frame {
        let node = row.node
        let s = scale
        let dx = (Double(node.left) + Double(node.width) / 2 - windowWidth / 2) * s
        let dy = (Double(node.top) + Double(node.height) / 2 - windowHeight / 2) * s
        let z = maxDepth > 0 ? Double(row.depth) / Double(maxDepth) * depthSpan : 0
        let narrowX = max(abs(cos(yaw)), 0.12)
        let narrowY = max(abs(cos(pitch)), 0.12)
        return Frame(
            x: dx * cos(yaw) + z * sin(yaw),
            y: dy * cos(pitch) + z * sin(pitch),
            width: max(Double(node.width) * s * narrowX, 1),
            height: max(Double(node.height) * s * narrowY, 1),
        )
    }
}

/// One element drawn as an outline with a faint fill, and its label when it has room.
struct DebugLayerRect: View {
    static let colors: [Color] = [.blue, .green, .orange, .purple, .pink, .red, .yellow]

    let row: DebugViewRow
    let frame: DebugLayerProjection.Frame
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        let color = isSelected ? Color.orange : Self.colors[row.depth % Self.colors.count]
        let label = row.node.label
        ZStack(alignment: .topLeading) {
            Rectangle().fill(color.opacity(isSelected ? 0.3 : 0.07))
            Rectangle().stroke(color, lineWidth: isSelected ? 2.0 : 0.8)
            if !label.isEmpty && frame.width > 28 && frame.height > 10 {
                Text(verbatim: label)
                    .font(.system(size: 8))
                    .lineLimit(1)
                    .foregroundColor(color)
                    .padding(1)
            }
        }
        .frame(width: frame.width, height: frame.height)
        .offset(x: frame.x, y: frame.y)
        .onTapGesture { select() }
    }
}

/// The selected layer's details, with buttons to walk the tree to its parent, child or neighbours.
struct DebugView3DDetails: View {
    let row: DebugViewRow?
    let tree: DebugViewTree?
    let select: (String) -> Void
    let rows: [DebugViewRow]

    var index: Int? {
        guard let row else { return nil }
        return rows.firstIndex { $0.id == row.id }
    }

    var parentID: String? {
        guard let row, let dot = row.id.lastIndex(of: ".") else { return nil }
        return String(row.id[row.id.startIndex..<dot])
    }

    var childID: String? {
        guard let row, !row.node.children.isEmpty else { return nil }
        let candidate = row.id + ".0"
        if rows.contains(where: { $0.id == candidate }) { return candidate }
        // The first child may be invisible; take the first shown one below this element.
        return rows.first { $0.id.hasPrefix(row.id + ".") }?.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let row, let tree {
                HStack {
                    Text(verbatim: row.node.name)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundColor(row.node.kind == "compose" ? Color.green : Color.primary)
                    Spacer()
                    NavigationLink("Details") {
                        DebugViewNodeDetailView(node: row.node, tree: tree)
                    }
                    .font(.footnote)
                }
                if !row.node.label.isEmpty {
                    Text(verbatim: row.node.label).font(.caption).lineLimit(1)
                }
                Text(verbatim: "\(tree.dp(row.node.width)) × \(tree.dp(row.node.height)) at \(tree.dp(row.node.left)), \(tree.dp(row.node.top)) · depth \(row.depth) · \(DebugViewNodeDetailView.kindName(row.node.kind))")
                    .font(.caption2)
                    .foregroundColor(Color.secondary)
                HStack {
                    Button("Parent") { if let parentID { select(parentID) } }
                        .disabled(parentID == nil)
                    Spacer()
                    Button("Child") { if let childID { select(childID) } }
                        .disabled(childID == nil)
                    Spacer()
                    Button("Previous") { step(-1) }
                        .disabled((index ?? 0) <= 0)
                    Spacer()
                    Button("Next") { step(1) }
                        .disabled((index ?? rows.count) >= rows.count - 1)
                    Spacer()
                    Button("Highlight") { debugHighlight([row.node]) }
                }
                .font(.footnote)
            } else {
                Text(verbatim: "Tap a layer to select it.")
                    .font(.footnote)
                    .foregroundColor(Color.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func step(_ delta: Int) {
        guard let index else { return }
        let target = index + delta
        if target >= 0 && target < rows.count { select(rows[target].id) }
    }
}
