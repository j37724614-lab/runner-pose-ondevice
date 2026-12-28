import Foundation

/// The runner's last detected box, and the box in the frames between two detections (S2,
/// `Config.detectorCadence`).
struct BBoxTracker {
    /// Detections in a row before frames may go without one. The person tracker needs a few to
    /// learn a new runner's speed: skipping from the third on lost a runner who had just come into
    /// view, and in one video moved on to a bystander.
    static let detectionsToLock = 5

    private(set) var lastBox: BBox?
    private(set) var lastFrame: Int?
    private var detectionsInARow = 0

    var isLocked: Bool { detectionsInARow >= Self.detectionsToLock }

    /// Feed a fresh detection result.
    mutating func observe(box: BBox, frame: Int) {
        lastBox = box
        lastFrame = frame
        detectionsInARow += 1
    }

    /// Drop the current track after a fresh detector miss, or when the runner is another person.
    mutating func reset() {
        self = BBoxTracker()
    }

    /// Box for a frame between the last detection and the `next` one, both of the same runner:
    /// linear in time. On 15 running videos detected every 2nd frame it overlapped the frame's own
    /// detection by 93 % (2026-12-28).
    func between(frame: Int, next: (frame: Int, box: BBox)) -> BBox? {
        guard let lastBox, let lastFrame, lastFrame < next.frame else { return nil }
        return Self.between((lastFrame, lastBox), next, at: frame)
    }

    static func between(_ a: (frame: Int, box: BBox), _ b: (frame: Int, box: BBox), at frame: Int) -> BBox {
        let t = Double(frame - a.frame) / Double(b.frame - a.frame)
        func line(_ a: Double, _ b: Double) -> Double { a + (b - a) * t }
        return BBox(
            x1: line(a.box.x1, b.box.x1),
            y1: line(a.box.y1, b.box.y1),
            x2: line(a.box.x2, b.box.x2),
            y2: line(a.box.y2, b.box.y2)
        )
    }
}
