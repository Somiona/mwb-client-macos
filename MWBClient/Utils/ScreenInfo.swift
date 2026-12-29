import AppKit

struct Desktop: Equatable, Sendable {
    let bounds: CGRect
    let primary: CGRect
    let displays: [CGRect]
    private let usable: [CGRect]

    init(displays: [CGRect], usable: [CGRect]? = nil) {
        precondition(!displays.isEmpty)
        self.displays = displays
        self.usable = usable ?? displays
        primary = displays.first(where: { $0.origin == .zero }) ?? displays[0]
        bounds = displays.reduce(.null) { $0.union($1) }
    }

    @MainActor static func current() -> Desktop {
        let main = CGDisplayBounds(CGMainDisplayID())
        func quartzFrame(_ frame: CGRect) -> CGRect {
            CGRect(x: frame.minX, y: main.height - frame.maxY, width: frame.width, height: frame.height)
        }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return Desktop(displays: [main]) }
        return Desktop(
            displays: screens.map { quartzFrame($0.frame) },
            usable: screens.map { quartzFrame($0.visibleFrame) })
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

    // Keep the pointer on the departure display. A background menu-bar app
    // cannot count on hiding the system cursor or detaching the device.
    func parkingPoint(near point: CGPoint, crossing edge: Edge? = nil) -> CGPoint {
        let display = screen(at: visiblePoint(point))
        let area = usable.first(where: { display.contains($0) && !$0.isEmpty }) ?? display
        let side = edge ?? Edge.allCases.min {
            $0.distance(from: point, in: display) < $1.distance(from: point, in: display)
        } ?? .right
        let safe = area.insetBy(dx: min(8, area.width / 4), dy: min(8, area.height / 4))
        let dx = min(48, safe.width / 2)
        let dy = min(48, safe.height / 2)
        let x = min(safe.maxX - dx, max(safe.minX + dx, point.x)).rounded()
        let y = min(safe.maxY - dy, max(safe.minY + dy, point.y)).rounded()
        switch side {
        case .left: return CGPoint(x: safe.minX, y: y)
        case .right: return CGPoint(x: safe.maxX, y: y)
        case .top: return CGPoint(x: x, y: safe.minY)
        case .bottom: return CGPoint(x: x, y: safe.maxY)
        }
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

    static let fileDropSide: CGFloat = 64

    // Finder can travel a long way along the edge before AppKit orders the
    // destination window front. Cover just the edge of the departure display.
    func dragInspectionFrame(at point: CGPoint, crossing edge: Edge) -> CGRect? {
        guard let screen = displays.first(where: { $0.contains(point) }) else { return nil }
        var strip = screen
        switch edge {
        case .left, .right:
            strip.size.width = min(Self.fileDropSide, screen.width)
            if edge == .right { strip.origin.x = screen.maxX - strip.width }
            strip = strip.insetBy(dx: 0, dy: CGRect.cornerInset)
        case .top, .bottom:
            strip.size.height = min(Self.fileDropSide, screen.height)
            if edge == .bottom { strip.origin.y = screen.maxY - strip.height }
            strip = strip.insetBy(dx: CGRect.cornerInset, dy: 0)
        }
        return strip.contains(point) ? strip : nil
    }

    func virtualPixel(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: primary.minX + point.x * primary.width / 65535,
            y: primary.minY + point.y * primary.height / 65535)
    }

    func virtualEdge(at point: CGPoint, blockCorners: Bool) -> Edge? {
        let pixel = virtualPixel(point)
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
    fileprivate static let cornerInset: CGFloat = 100

    fileprivate func boundary(at point: CGPoint) -> Edge? {
        if point.x < minX + 1 { return .left }
        if point.x >= maxX - 1 { return .right }
        if point.y < minY + 1 { return .top }
        if point.y >= maxY - 1 { return .bottom }
        return nil
    }

    fileprivate func nearCorner(_ point: CGPoint) -> Bool {
        min(abs(point.x - minX), abs(point.x - maxX)) < Self.cornerInset
            && min(abs(point.y - minY), abs(point.y - maxY)) < Self.cornerInset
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
