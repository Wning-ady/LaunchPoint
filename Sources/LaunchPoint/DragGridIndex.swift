import CoreGraphics
import Foundation

/// 按实际中心建立行列索引。先查最近的一格，缺格或排除源格时再精确比较。
struct DragGridIndex {
    private var xs: [CGFloat] = []
    private var ys: [CGFloat] = []
    private var rows: [CGFloat: [CGFloat: String]] = [:]
    private var frames: [String: CGRect]

    init(_ frames: [String: CGRect] = [:]) {
        self.frames = frames
        xs = Set(frames.values.map(\.midX)).sorted()
        ys = Set(frames.values.map(\.midY)).sorted()
        for (id, frame) in frames { rows[frame.midY, default: [:]][frame.midX] = id }
    }

    private func closest(_ value: CGFloat, in axis: [CGFloat]) -> CGFloat {
        var low = 0, high = axis.count - 1
        while low < high {
            let mid = (low + high) / 2
            if value <= (axis[mid] + axis[mid + 1]) / 2 { high = mid }
            else { low = mid + 1 }
        }
        return axis[low]
    }

    func nearest(_ point: CGPoint, excluding source: String? = nil) -> (String, CGRect)? {
        guard !frames.isEmpty else { return nil }
        let x = closest(point.x, in: xs), y = closest(point.y, in: ys)
        if let id = rows[y]?[x], id != source, let frame = frames[id] { return (id, frame) }
        var best: (String, CGRect)?
        var distance = CGFloat.infinity
        for (id, frame) in frames where id != source {
            let dx = frame.midX - point.x, dy = frame.midY - point.y
            let d = dx * dx + dy * dy
            if d < distance { best = (id, frame); distance = d }
        }
        return best
    }
}
