import AppKit

struct Desktop: Equatable {
    let bounds: CGRect
    let displays: [CGRect]

    init(displays: [CGRect]) {
        self.displays = displays
        bounds = displays.reduce(.null) { $0.union($1) }
    }

    @MainActor static func current() -> Desktop {
        let height = CGDisplayBounds(CGMainDisplayID()).height
        return Desktop(
            displays: NSScreen.screens.map {
                let frame = $0.frame
                return CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
            })
    }

    func quartz(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: bounds.minX + point.x * (bounds.width - 1) / 65535,
            y: bounds.minY + point.y * (bounds.height - 1) / 65535)
    }

    func normalized(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: (point.x - bounds.minX) * 65535 / (bounds.width - 1),
            y: (point.y - bounds.minY) * 65535 / (bounds.height - 1)
        ).clamped
    }

    func edge(at point: CGPoint, blockCorners: Bool) -> Edge? {
        if blockCorners
            && displays.contains(where: {
                let x = min(abs(point.x - $0.minX), abs(point.x - $0.maxX))
                let y = min(abs(point.y - $0.minY), abs(point.y - $0.maxY))
                return x < 100 && y < 100
            })
        {
            return nil
        }
        if point.x <= bounds.minX { return .left }
        if point.x >= bounds.maxX - 1 { return .right }
        if point.y <= bounds.minY { return .top }
        if point.y >= bounds.maxY - 1 { return .bottom }
        return nil
    }

    func landing(from edge: Edge, at point: CGPoint) -> CGPoint {
        let dx = 2 * 65535 / bounds.width
        let dy = 2 * 65535 / bounds.height
        switch edge {
        case .left: return CGPoint(x: 65535 - dx, y: point.y)
        case .right: return CGPoint(x: dx, y: point.y)
        case .top: return CGPoint(x: point.x, y: 65535 - dy)
        case .bottom: return CGPoint(x: point.x, y: dy)
        }
    }
}

extension CGPoint {
    var clamped: CGPoint { CGPoint(x: min(65535, max(0, x)), y: min(65535, max(0, y))) }

    static let center = CGPoint(x: 32768, y: 32768)

    @MainActor static var pointer: CGPoint {
        let point = NSEvent.mouseLocation
        return CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
    }
}
