import AppKit

struct Desktop: Equatable, Sendable {
    let bounds: CGRect
    let primary: CGRect
    let displays: [CGRect]

    init(displays: [CGRect]) {
        precondition(!displays.isEmpty)
        self.displays = displays
        primary = displays.first(where: { $0.origin == .zero }) ?? displays[0]
        bounds = displays.reduce(.null) { $0.union($1) }
    }

    @MainActor static func current() -> Desktop {
        let main = CGDisplayBounds(CGMainDisplayID())
        let screens = NSScreen.screens.map { screen in
            let frame = screen.frame
            return CGRect(x: frame.minX, y: main.height - frame.maxY, width: frame.width, height: frame.height)
        }
        return Desktop(displays: screens.isEmpty ? [main] : screens)
    }

    func quartz(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: min(bounds.maxX - 1, bounds.minX + point.x * bounds.width / 65535),
            y: min(bounds.maxY - 1, bounds.minY + point.y * bounds.height / 65535))
    }

    func normalized(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: (point.x - bounds.minX) * 65535 / bounds.width,
            y: (point.y - bounds.minY) * 65535 / bounds.height
        ).clamped
    }

    func screen(at point: CGPoint) -> CGRect {
        displays.first(where: { $0.contains(point) }) ?? primary
    }

    func parkingPoint(near point: CGPoint) -> CGPoint {
        let screen = screen(at: point)
        return CGPoint(x: screen.midX.rounded(), y: screen.midY.rounded())
    }

    // The desktop's bounding rectangle can include gaps between offset displays.
    func visiblePoint(_ proposed: CGPoint, crossing edge: Edge? = nil) -> CGPoint {
        var closest = CGPoint.zero
        var shortest = CGFloat.infinity
        for screen in displays {
            // A return through a gap must still land on the side we entered.
            switch edge {
            case .left where screen.maxX != bounds.maxX, .right where screen.minX != bounds.minX,
                .top where screen.maxY != bounds.maxY, .bottom where screen.minY != bounds.minY:
                continue
            default: break
            }
            if screen.contains(proposed) { return proposed }
            let candidate = CGPoint(
                x: min(screen.maxX - 1, max(screen.minX, proposed.x)),
                y: min(screen.maxY - 1, max(screen.minY, proposed.y)))
            let distance = candidate.distance(to: proposed)
            if distance < shortest {
                closest = candidate
                shortest = distance
            }
        }
        return closest
    }

    func edge(at point: CGPoint, blockCorners: Bool) -> Edge? {
        guard let edge = bounds.boundary(at: point) else { return nil }
        return blockCorners && displays.contains(where: { $0.nearCorner(point) }) ? nil : edge
    }

    func virtualEdge(at point: CGPoint, blockCorners: Bool) -> Edge? {
        let pixel = CGPoint(
            x: primary.minX + point.x * primary.width / 65535,
            y: primary.minY + point.y * primary.height / 65535)
        guard let edge = primary.boundary(at: pixel) else { return nil }
        return blockCorners && primary.nearCorner(pixel) ? nil : edge
    }

    func landing(from edge: Edge, at point: CGPoint, virtual: Bool = false) -> CGPoint {
        let extent = virtual ? primary : bounds
        let dx = 2 * 65535 / extent.width
        let dy = 2 * 65535 / extent.height
        switch edge {
        case .left: return CGPoint(x: 65535 - dx, y: point.y)
        case .right: return CGPoint(x: dx, y: point.y)
        case .top: return CGPoint(x: point.x, y: 65535 - dy)
        case .bottom: return CGPoint(x: point.x, y: dy)
        }
    }
}

extension CGRect {
    fileprivate func boundary(at point: CGPoint) -> Edge? {
        if point.x < minX + 1 { return .left }
        if point.x >= maxX - 1 { return .right }
        if point.y < minY + 1 { return .top }
        if point.y >= maxY - 1 { return .bottom }
        return nil
    }

    fileprivate func nearCorner(_ point: CGPoint) -> Bool {
        min(abs(point.x - minX), abs(point.x - maxX)) < 100
            && min(abs(point.y - minY), abs(point.y - maxY)) < 100
    }
}

extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat { hypot(x - other.x, y - other.y) }
    var clamped: CGPoint { CGPoint(x: min(65535, max(0, x)), y: min(65535, max(0, y))) }

    static let center = CGPoint(x: 32768, y: 32768)

    @MainActor static var pointer: CGPoint {
        let point = NSEvent.mouseLocation
        return CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
    }
}
