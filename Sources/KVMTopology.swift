import CoreGraphics
import Foundation

enum KVMSide: UInt8, Decodable {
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
    }

    struct Seam: Equatable {
        let display: Display
        let side: KVMSide
        let span: ClosedRange<CGFloat>

        func contains(_ point: CGPoint) -> Bool {
            let distance = (side.normal(point) - side.fixed(display.rect)) * (side.low ? 1 : -1)
            return (-0.5...2).contains(distance) && span.contains(side.axis(point))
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

    static func read(side: KVMSide, corners: CGFloat) -> Self {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0, count <= 256 else {
            return Self(displays: [], side: side, corners: corners)
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else {
            return Self(displays: [], side: side, corners: corners)
        }
        return Self(displays: ids.prefix(Int(count)).map { Display(id: $0, rect: CGDisplayBounds($0)) },
                    side: side, corners: corners)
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
    private var armed = true
    private var cooldown: UInt64 = 0

    mutating func switched(at now: UInt64) {
        sample = nil
        armed = false
        cooldown = now &+ 250
    }

    mutating func move(point: CGPoint, delta: CGPoint, dragging: Bool, at now: UInt64,
                       topology: KVMTopology, settings: Settings) -> KVMTopology.Seam? {
        let seam = topology.seams.first { $0.contains(point) }
        guard let seam else {
            sample = nil
            armed = true
            return nil
        }
        let push = seam.side.outward(delta)
        guard settings.enabled, armed, now >= cooldown, push > 0, !dragging else {
            sample = nil
            return nil
        }
        if let old = sample, old.seam == seam, now &- old.last <= 300 {
            sample = (seam, old.first, now, old.push + push)
        } else {
            sample = (seam, now, now, push)
        }
        guard let current = sample, !settings.resistance ||
            (now &- current.first >= settings.dwellMs && current.push >= settings.pushDp) else { return nil }
        switched(at: now)
        return seam
    }
}
