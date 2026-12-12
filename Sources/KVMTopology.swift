import ColorSync

import CoreGraphics
import Foundation

enum KVMSide: UInt8, CaseIterable, Decodable {
    case left, right, top, bottom

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        guard let side = ["left": Self.left, "right": .right, "top": .top, "bottom": .bottom][value] else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid edge"))
        }
        self = side
    }

    var vertical: Bool { self == .left || self == .right }
    var low: Bool { self == .left || self == .top }
    var opposite: Self {
        switch self {
        case .left: return .right
        case .right: return .left
        case .top: return .bottom
        case .bottom: return .top
        }
    }
    func fixed(_ rect: CGRect) -> CGFloat {
        vertical ? (low ? rect.minX : rect.maxX) : (low ? rect.minY : rect.maxY)
    }
    func axis(_ p: CGPoint) -> CGFloat { vertical ? p.y : p.x }
    func normal(_ p: CGPoint) -> CGFloat { vertical ? p.x : p.y }
    func outward(_ delta: CGPoint) -> CGFloat { normal(delta) * (low ? -1 : 1) }
}

struct KVMTopology {
    struct Display: Equatable {
        let id: CGDirectDisplayID
        let rect: CGRect
        let stableID: String

        init(id: CGDirectDisplayID, rect: CGRect, stableID: String? = nil) {
            self.id = id
            self.rect = rect
            self.stableID = stableID ?? String(id)
        }

        var node: String { "display:" + stableID }
    }

    struct Band: Decodable {
        let edge: UInt8
        let span: [UInt16]
    }

    struct Destination: Decodable {
        let node: String
        let side: KVMSide
        let position: UInt16
    }

    struct Link: Decodable {
        let from: String
        let fromSide: KVMSide
        let fromSpan: [UInt16]
        let to: String
        let toSide: KVMSide
        let toSpan: [UInt16]
        let bidirectional: Bool

        var reversed: Self {
            .init(from: to, fromSide: toSide, fromSpan: toSpan, to: from,
                  toSide: fromSide, toSpan: fromSpan, bidirectional: bidirectional)
        }
    }

    struct Layout: Decodable {
        struct RemoteNode: Decodable { let id: String }
        var remoteNodes: [RemoteNode] = []
        var links: [Link] = []
        var usesLegacyEdge: Bool { remoteNodes.isEmpty && links.isEmpty }
    }

    struct Route: Equatable {
        let seam: Seam
        let target: String
        let fromSpan: [UInt16]
        let toSpan: [UInt16]

        func position(_ point: CGPoint) -> UInt16 {
            let input = Int(seam.fullEdge.encode(point))
            let first = Int(fromSpan[0])
            let width = Int(fromSpan[1]) - first
            let mapped = min(width, max(0, input - first)) * Int(toSpan[1] - toSpan[0])
            return toSpan[0] + UInt16((mapped + width / 2) / width)
        }
    }

    struct Seam: Equatable {
        let display: Display
        let side: KVMSide
        let span: ClosedRange<CGFloat>

        var fullEdge: Self {
            let rect = display.rect
            return Self(display: display, side: side,
                        span: side.vertical ? rect.minY...rect.maxY : rect.minX...rect.maxX)
        }

        func clipped(to normalized: [UInt16]) -> Self? {
            guard normalized.count == 2, normalized[0] < normalized[1] else { return nil }
            let full = fullEdge.span
            let size = full.upperBound - full.lowerBound
            let lower = max(span.lowerBound, full.lowerBound + size * CGFloat(normalized[0]) / 65535)
            let upper = min(span.upperBound, full.lowerBound + size * CGFloat(normalized[1]) / 65535)
            return lower < upper ? Self(display: display, side: side, span: lower...upper) : nil
        }

        func contains(_ point: CGPoint) -> Bool {
            let distance = (side.normal(point) - side.fixed(display.rect)) * (side.low ? 1 : -1)
            return (-0.5...4).contains(distance) && span.contains(side.axis(point))
        }

        func encode(_ point: CGPoint) -> UInt16 {
            let fraction = (side.axis(point) - span.lowerBound) / (span.upperBound - span.lowerBound)
            return UInt16((min(1, max(0, fraction)) * 65535).rounded())
        }

        func decode(_ position: UInt16) -> CGPoint {
            let along = span.lowerBound + CGFloat(position) / 65535 * (span.upperBound - span.lowerBound)
            let normal = side.fixed(display.rect) + (side.low ? 8 : -8)
            return side.vertical ? CGPoint(x: normal, y: along) : CGPoint(x: along, y: normal)
        }
    }

    let displays: [Display]
    let seams: [Seam]

    init(displays: [Display], side: KVMSide, corners: CGFloat) {
        var distinct: [Display] = []
        for display in displays where !display.rect.isEmpty && !distinct.contains(where: { $0.rect == display.rect }) {
            distinct.append(display)
        }
        self.displays = distinct
        seams = distinct.flatMap { display -> [Seam] in
            let rect = display.rect
            let low = (side.vertical ? rect.minY : rect.minX) + corners
            let high = (side.vertical ? rect.maxY : rect.maxX) - corners
            guard low < high else { return [] }
            var segments = [low...high]
            let border = side.fixed(rect)
            for other in distinct where other != display {
                let r = other.rect
                let minNormal = side.vertical ? r.minX : r.minY
                let maxNormal = side.vertical ? r.maxX : r.maxY
                let covers = side.low ? minNormal < border && border <= maxNormal
                    : minNormal <= border && border < maxNormal
                guard covers else { continue }
                let start = side.vertical ? r.minY : r.minX
                let end = side.vertical ? r.maxY : r.maxX
                segments = segments.flatMap { segment -> [ClosedRange<CGFloat>] in
                    guard end >= segment.lowerBound, start <= segment.upperBound else { return [segment] }
                    var residual: [ClosedRange<CGFloat>] = []
                    if start > segment.lowerBound { residual.append(segment.lowerBound...start.nextDown) }
                    if end < segment.upperBound { residual.append(end.nextUp...segment.upperBound) }
                    return residual
                }
            }
            return segments.filter { $0.lowerBound < $0.upperBound }.map { Seam(display: display, side: side, span: $0) }
        }
    }

    init(displays: [Display], seams: [Seam]) {
        self.displays = displays
        self.seams = seams
    }

    func routes(_ layout: Layout, primary: CGDirectDisplayID, corners: CGFloat,
                ready: Set<String>) -> [Route] {
        let outgoing = layout.links + layout.links.filter(\.bidirectional).map(\.reversed)
        return outgoing.flatMap { link -> [Route] in
            guard link.to.hasPrefix("peer:"), link.toSpan.count == 2, link.toSpan[0] < link.toSpan[1] else { return [] }
            let target = String(link.to.dropFirst(5))
            guard ready.contains(target) else { return [] }
            return Self(displays: displays, side: link.fromSide, corners: corners).seams.compactMap { seam in
                let display = seam.display
                guard (display.node == link.from || (link.from == "display:primary" && primary == display.id)),
                      let clipped = seam.clipped(to: link.fromSpan) else { return nil }
                return Route(seam: clipped, target: target, fromSpan: link.fromSpan, toSpan: link.toSpan)
            }
        }
    }

    static func read(side: KVMSide, corners: CGFloat) -> Self {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0, count <= 256 else {
            return Self(displays: [], side: side, corners: corners)
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else {
            return Self(displays: [], side: side, corners: corners)
        }
        return Self(displays: ids.prefix(Int(count)).map { id in
            let stable = CGDisplayCreateUUIDFromDisplayID(id).map {
                (CFUUIDCreateString(nil, $0.takeRetainedValue()) as String).lowercased()
            }
            return Display(id: id, rect: CGDisplayBounds(id), stableID: stable)
        },
                    side: side, corners: corners)
    }

    func returnPoint(entry: CGPoint, seam: Seam?, position: UInt16?, primary: CGDirectDisplayID) -> CGPoint? {
        if let seam, displays.contains(seam.display), let position {
            return project(seam.decode(position))
        }
        let origin = displays.first { $0.rect.contains(entry) } ?? displays.first { $0.id == primary } ?? displays.first
        return origin.map { CGPoint(x: $0.rect.midX, y: $0.rect.midY) }
    }

    func project(_ point: CGPoint) -> CGPoint? {
        displays.map { display -> CGPoint in
            let rect = display.rect
            return CGPoint(x: min(max(point.x, rect.minX + 1), rect.maxX - 1),
                           y: min(max(point.y, rect.minY + 1), rect.maxY - 1))
        }.min { a, b in
            hypot(a.x - point.x, a.y - point.y) < hypot(b.x - point.x, b.y - point.y)
        }
    }
}

struct KVMEdgePressure {
    struct Settings: Decodable {
        var enabled = true
        var side = KVMSide.right
        var resistance = true
        var dwellMs: UInt64 = 120
        var pushDp: CGFloat = 8
        var cornerDp: CGFloat = 24
    }

    private var sample: (seam: KVMTopology.Seam, first: UInt64, last: UInt64, push: CGFloat)?
    private(set) var progress: CGFloat = 0
    var activeSeam: KVMTopology.Seam? { sample?.seam }
    mutating func cancel() {
        sample = nil
        progress = 0
    }

    private var armed = true
    private var cooldown: UInt64 = 0

    mutating func switched(at now: UInt64) {
        cancel()
        armed = false
        cooldown = now &+ 250
    }

    mutating func move(point: CGPoint, delta: CGPoint, dragging: Bool, at now: UInt64,
                       topology: KVMTopology, settings: Settings) -> KVMTopology.Seam? {
        let seam = topology.seams.first { $0.contains(point) }
        guard let seam else {
            cancel()
            armed = true
            return nil
        }
        let push = seam.side.outward(delta)
        guard settings.enabled, armed, now >= cooldown, !dragging, push >= -2 else {
            cancel()
            return nil
        }
        if let old = sample, old.seam != seam || now &- old.last > 300 { cancel() }
        // Tangential motion preserves pressure without extending the last outward push.
        guard push > 0 else { return nil }
        if let old = sample {
            sample = (seam, old.first, now, old.push + push)
        } else {
            sample = (seam, now, now, push)
        }
        guard let current = sample else { return nil }
        let time = settings.dwellMs == 0 ? 1 : min(1, CGFloat(now &- current.first) / CGFloat(settings.dwellMs))
        let distance = settings.pushDp == 0 ? 1 : min(1, current.push / settings.pushDp)
        progress = (time + distance) / 2
        guard !settings.resistance || (time >= 1 && distance >= 1) else { return nil }
        switched(at: now)
        return seam
    }
}
