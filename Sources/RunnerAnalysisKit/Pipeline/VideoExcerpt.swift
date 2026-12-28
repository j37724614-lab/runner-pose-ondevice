import Foundation

/// Some frames of an MP4 or MOV file, as the file's own bytes: written back to their places in a file
/// of the same size, a decoder reads the same pixels, frame numbers and orientation as from the whole
/// video. Nothing is encoded again: even a good JPEG of the landing moved the sand mark by up to 10 cm.
struct VideoExcerpt: Codable, Sendable, Equatable {
    struct Piece: Codable, Sendable, Equatable {
        var offset: Int
        var data: Data
    }

    var fileSize: Int
    var pieces: [Piece]

    /// A decoder gives a frame only once it has read some of the next ones.
    static let framesReadAhead = 16
    /// OpenCV looks for the key frame this many frames before the one it is asked for.
    static let framesReadBefore = 16

    /// The first frame and `frames`, counted in the order they are shown; nil when the file is not
    /// laid out as cameras write it (one `moov`, its video samples in `mdat`).
    init?(of url: URL, frames: ClosedRange<Int>) throws {
        let file = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let boxes = MP4Box.children(of: file, in: 0..<file.count),
              let samples = MP4Samples(file: file, boxes: boxes)
        else { return nil }
        let wanted = [
            samples.indices(showing: 0...Self.framesReadAhead),
            samples.indices(
                showing: max(0, frames.lowerBound - Self.framesReadBefore)...(frames.upperBound + Self.framesReadAhead)
            ),
        ]
        // everything but the samples: the index of the file, and the header of the box they are in
        var ranges = boxes.map { $0.type == "mdat" ? $0.range.lowerBound..<$0.content.lowerBound : $0.range }
        ranges += wanted.flatMap { $0.map { samples.ranges[$0] } }
        guard ranges.allSatisfy({ $0.lowerBound >= 0 && $0.upperBound <= file.count }) else { return nil }
        fileSize = file.count
        pieces = Self.joined(ranges).map { Piece(offset: $0.lowerBound, data: Data(file[$0])) }
    }

    /// The ranges in order, those that touch or overlap as one.
    private static func joined(_ ranges: [Range<Int>]) -> [Range<Int>] {
        var joined: [Range<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = joined.last, range.lowerBound <= last.upperBound {
                joined[joined.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                joined.append(range)
            }
        }
        return joined
    }
}

/// One box of an MP4 file: its size, its four-letter type, its content.
private struct MP4Box {
    var type: String
    var range: Range<Int>
    var content: Range<Int>

    /// The boxes that fill `range`; nil when they do not add up.
    static func children(of file: Data, in range: Range<Int>) -> [MP4Box]? {
        var boxes: [MP4Box] = []
        var start = range.lowerBound
        while start < range.upperBound {
            guard range.upperBound - start >= 8 else { return nil }
            var size = file.integer(at: start, bytes: 4)
            var header = 8
            if size == 1 {
                guard range.upperBound - start >= 16 else { return nil }
                size = file.integer(at: start + 8, bytes: 8)
                header = 16
            } else if size == 0 { // to the end of the file
                size = range.upperBound - start
            }
            guard size >= header, size <= range.upperBound - start else { return nil }
            boxes.append(MP4Box(
                type: String(decoding: file[(start + 4)..<(start + 8)], as: UTF8.self),
                range: start..<(start + size),
                content: (start + header)..<(start + size)
            ))
            start += size
        }
        return boxes
    }

    /// The first box at `path` below this one.
    func child(_ path: String..., of file: Data) -> MP4Box? {
        path.reduce(self) { box, type in
            box.flatMap { Self.children(of: file, in: $0.content) }?.first { $0.type == type }
        }
    }
}

/// Where every frame of the video track is in the file, in the order they are stored.
private struct MP4Samples {
    var ranges: [Range<Int>] = []
    private var isKeyFrame: [Bool]
    /// The stored indices in the order the frames are shown.
    private var shown: [Int]

    init?(file: Data, boxes: [MP4Box]) {
        guard let moov = boxes.first(where: { $0.type == "moov" }),
              let tracks = MP4Box.children(of: file, in: moov.content)?.filter({ $0.type == "trak" }),
              let media = tracks.lazy.compactMap({ $0.child("mdia", of: file) }).first(where: { media in
                  // version and flags, a reserved word, then what the track holds
                  guard let handler = media.child("hdlr", of: file), handler.content.count >= 12 else { return false }
                  let start = handler.content.lowerBound + 8
                  return file[start..<(start + 4)].elementsEqual("vide".utf8)
              }),
              let index = media.child("minf", "stbl", of: file),
              let sizes = Self.sizes(index, file),
              let offsets = Self.chunkOffsets(index, file),
              let chunks = Self.table("stsc", columns: 3, in: index, file),
              let durations = Self.table("stts", columns: 2, in: index, file),
              !sizes.isEmpty
        else { return nil }

        for (row, run) in chunks.enumerated() {
            let nextRun = row + 1 < chunks.count ? chunks[row + 1][0] : offsets.count + 1
            guard run[0] >= 1, nextRun >= run[0], nextRun <= offsets.count + 1 else { return nil }
            for chunk in run[0]..<nextRun {
                var start = offsets[chunk - 1]
                for _ in 0..<run[1] where ranges.count < sizes.count {
                    ranges.append(start..<(start + sizes[ranges.count]))
                    start += sizes[ranges.count - 1]
                }
            }
        }
        guard ranges.count == sizes.count else { return nil }

        // without a table every frame is a key frame
        let keyFrames = Self.table("stss", columns: 1, in: index, file).map { Set($0.map { $0[0] - 1 }) }
        isKeyFrame = sizes.indices.map { keyFrames?.contains($0) ?? true }

        var time = 0
        let decodeTimes = durations.flatMap { run in
            (0..<run[0]).map { _ in defer { time += run[1] }; return time }
        }
        // signed in the newer version of the box; written so in both by the iPhone
        let delays = (Self.table("ctts", columns: 2, in: index, file) ?? []).flatMap { run in
            Array(repeating: Int(Int32(truncatingIfNeeded: run[1])), count: run[0])
        }
        guard decodeTimes.count == sizes.count, delays.isEmpty || delays.count == sizes.count else { return nil }
        shown = sizes.indices.sorted {
            (decodeTimes[$0] + (delays.isEmpty ? 0 : delays[$0]), $0)
                < (decodeTimes[$1] + (delays.isEmpty ? 0 : delays[$1]), $1)
        }
    }

    /// The stored frames a decoder reads to show `frames`: from the key frame before them.
    func indices(showing frames: ClosedRange<Int>) -> ClosedRange<Int> {
        let stored = shown[min(frames.lowerBound, shown.count - 1)...min(frames.upperBound, shown.count - 1)]
        let first = stored.min()!
        return (isKeyFrame[...first].lastIndex(of: true) ?? 0)...stored.max()!
    }

    private static func sizes(_ index: MP4Box, _ file: Data) -> [Int]? {
        guard let box = index.child("stsz", of: file), box.content.count >= 12 else { return nil }
        let start = box.content.lowerBound
        let size = file.integer(at: start + 4, bytes: 4), count = file.integer(at: start + 8, bytes: 4)
        if size > 0 { return Array(repeating: size, count: count) }
        guard box.content.count >= 12 + 4 * count else { return nil }
        return (0..<count).map { file.integer(at: start + 12 + 4 * $0, bytes: 4) }
    }

    private static func chunkOffsets(_ index: MP4Box, _ file: Data) -> [Int]? {
        (table("stco", columns: 1, in: index, file) ?? table("co64", columns: 1, bytes: 8, in: index, file))?
            .map { $0[0] }
    }

    /// The rows of a table box: version and flags, the row count, then the rows.
    private static func table(
        _ type: String, columns: Int, bytes: Int = 4, in index: MP4Box, _ file: Data
    ) -> [[Int]]? {
        guard let box = index.child(type, of: file), box.content.count >= 8 else { return nil }
        let start = box.content.lowerBound + 8
        let count = file.integer(at: start - 4, bytes: 4)
        guard box.content.count >= 8 + count * columns * bytes else { return nil }
        return (0..<count).map { row in
            (0..<columns).map { file.integer(at: start + (row * columns + $0) * bytes, bytes: bytes) }
        }
    }
}

private extension Data {
    /// The big-endian integer at `offset`.
    func integer(at offset: Int, bytes: Int) -> Int {
        self[offset..<(offset + bytes)].reduce(0) { $0 << 8 | Int($1) }
    }
}
