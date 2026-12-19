import CoreGraphics
import Foundation

@main
struct DragGridIndexFixture {
    static func main() {
        var frames: [String: CGRect] = [:]
        for i in 0..<97 {
            frames[String(i)] = CGRect(x: 15 + i % 10 * 125, y: i / 10 * 140 - 90, width: 90, height: 115)
        }
        let grid = DragGridIndex(frames)
        precondition(DragGridIndex().nearest(.zero) == nil)
        let points = (0..<20000).map { i in CGPoint(x: (i * 37) % 1300, y: (i * 97) % 1440 - 110) }
        func distance(_ frame: CGRect, _ point: CGPoint) -> CGFloat {
            let x = frame.midX - point.x, y = frame.midY - point.y
            return x*x + y*y
        }
        let start = ProcessInfo.processInfo.systemUptime
        let old = points.map { p -> CGFloat in
            var best = CGFloat.infinity
            for (id, f) in frames where id != "35" { best = min(best, distance(f,p)) }
            return best
        }
        let middle = ProcessInfo.processInfo.systemUptime
        let new = points.map { p -> CGFloat in
            let (id, frame) = grid.nearest(p, excluding: "35")!
            precondition(id != "35")
            return distance(frame, p)
        }
        let end = ProcessInfo.processInfo.systemUptime
        precondition(old == new)
        precondition(grid.nearest(CGPoint(x: 685, y: 387))?.0 == "35")
        print("PASS 20000 points, scan ms", (middle-start)*1000, "index ms", (end-middle)*1000)
    }
}
