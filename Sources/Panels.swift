// Finding the "panel" under the pointer on a slide: one figure, one block of text, one
// table. The frame style uses it to fit itself to what is being pointed at.
//
// A slide is content on a plain background, and its panels are kept apart by gutters of
// that background. So a panel is found by starting at the pointer and pushing each side of
// a box outwards until there is an empty band, at least `gap` thick, along that whole side.
//
// Foundation only, so the tests can build it.

import Foundation

/// Which pixels of a (shrunken) screen image are content, as opposed to background, with a
/// summed-area table so "is there any content in this box" is four lookups.
struct ContentMask {
    let width: Int, height: Int
    private let sums: [Int32]

    /// `content` is row by row, top row first.
    init(width: Int, height: Int, content: [Bool]) {
        self.width = width
        self.height = height
        var s = [Int32](repeating: 0, count: (width + 1) * (height + 1))
        for y in 0..<height {
            var row: Int32 = 0
            for x in 0..<width {
                if content[y * width + x] { row += 1 }
                s[(y + 1) * (width + 1) + x + 1] = s[y * (width + 1) + x + 1] + row
            }
        }
        sums = s
    }

    /// Content pixels in the box, left and top inclusive, right and bottom exclusive.
    func count(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Int {
        let a = max(0, min(x0, width)), b = max(0, min(x1, width)), c = max(0, min(y0, height)), d = max(0, min(y1, height))
        guard b > a, d > c else { return 0 }
        let w = width + 1
        return Int(sums[d * w + b] - sums[c * w + b] - sums[d * w + a] + sums[c * w + a])
    }

    func any(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Bool { count(x0, y0, x1, y1) > 0 }

    /// Build a mask from BGRA pixels, taking every `step`th pixel each way. The background
    /// is whatever colour is most common; anything clearly different from it is content.
    static func from(bgra base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, step: Int) -> ContentMask {
        let w = max(1, width / step), h = max(1, height / step)
        var bins = [Int](repeating: 0, count: 4096)
        var pixels = [UInt32](repeating: 0, count: w * h)
        for y in 0..<h {
            let row = base + y * step * bytesPerRow
            for x in 0..<w {
                let p = row.load(fromByteOffset: x * step * 4, as: UInt32.self)
                pixels[y * w + x] = p
                let b = Int(p & 0xFF) >> 4, g = Int((p >> 8) & 0xFF) >> 4, r = Int((p >> 16) & 0xFF) >> 4
                bins[r << 8 | g << 4 | b] += 1
            }
        }
        let top = bins.indices.max { bins[$0] < bins[$1] } ?? 0
        let br = (top >> 8) * 16 + 8, bg = ((top >> 4) & 15) * 16 + 8, bb = (top & 15) * 16 + 8
        let content = pixels.map { p -> Bool in
            let b = Int(p & 0xFF), g = Int((p >> 8) & 0xFF), r = Int((p >> 16) & 0xFF)
            return abs(r - br) + abs(g - bg) + abs(b - bb) > 54
        }
        return ContentMask(width: w, height: h, content: content)
    }
}

struct PixelBox: Equatable {
    var x0: Int, y0: Int, x1: Int, y1: Int        // right and bottom exclusive
    var width: Int { x1 - x0 }
    var height: Int { y1 - y0 }
}

enum Panels {
    /// The block of content around (x, y). Nil when there is nothing near the point.
    ///
    /// Sideways, the block ends at an empty band at least `gap` pixels wide: the gutter
    /// between columns or between figures set side by side.
    ///
    /// Up and down, a fixed gap does not work, because the space between the lines of a
    /// list is nearly as large as the space between a title and what is under it. So the
    /// gap that may be crossed depends on what is on either side of it: about twice the
    /// height of the smaller of the two bands of content, kept between `gap` and three
    /// times `gap`. Lines of text of the same size join into one block. A thin rule, or a
    /// heading in larger type with more room under it, does not get pulled in.
    static func block(in m: ContentMask, x: Int, y: Int, gap: Int) -> PixelBox? {
        let gap = max(1, gap), tallest = gap * 3
        // Start from the nearest content, so pointing at the white beside a figure still finds it.
        var reach = 0
        let limit = max(m.width, m.height) / 4
        while !m.any(x - reach, y - reach, x + reach + 1, y + reach + 1) {
            reach += 1
            if reach > limit { return nil }
        }
        var box = PixelBox(x0: max(0, x - reach), y0: max(0, y - reach), x1: min(m.width, x + reach + 1), y1: min(m.height, y + reach + 1))
        trim(&box, m)

        func row(_ r: Int) -> Bool { m.any(box.x0, r, box.x1, r + 1) }
        /// How many rows of content there are in a run from `r`, going in `step`'s direction.
        func run(from r: Int, step: Int) -> Int {
            var n = 0, at = r
            while at >= 0, at < m.height, row(at), n < m.height { n += 1; at += step }
            return n
        }
        /// Grow one row, or across one gap, in `step`'s direction. False when the block ends here.
        func grow(_ step: Int) -> Bool {
            let edge = step < 0 ? box.y0 - 1 : box.y1               // the first row beyond the box
            guard edge >= 0, edge < m.height else { return false }
            var empty = 0
            while edge + empty * step >= 0, edge + empty * step < m.height, !row(edge + empty * step) {
                empty += 1
                if empty > tallest { return false }
            }
            let far = edge + empty * step
            guard far >= 0, far < m.height else { return false }
            if empty > 0 {
                let here = run(from: edge - step, step: -step), there = run(from: far, step: step)
                guard empty <= min(max(min(here, there) * 2, gap), tallest) else { return false }
            }
            if step < 0 { box.y0 = far } else { box.y1 = far + 1 }
            return true
        }

        for _ in 0..<24 {
            let before = box
            while box.x0 > 0, m.any(box.x0 - gap, box.y0, box.x0, box.y1) { box.x0 -= 1 }
            while box.x1 < m.width, m.any(box.x1, box.y0, box.x1 + gap, box.y1) { box.x1 += 1 }
            while grow(-1) {}
            while grow(1) {}
            if box == before { break }
        }
        trim(&box, m)
        return box
    }

    /// Shrink a box to the content inside it.
    private static func trim(_ box: inout PixelBox, _ m: ContentMask) {
        while box.x1 - box.x0 > 1, !m.any(box.x0, box.y0, box.x0 + 1, box.y1) { box.x0 += 1 }
        while box.x1 - box.x0 > 1, !m.any(box.x1 - 1, box.y0, box.x1, box.y1) { box.x1 -= 1 }
        while box.y1 - box.y0 > 1, !m.any(box.x0, box.y0, box.x1, box.y0 + 1) { box.y0 += 1 }
        while box.y1 - box.y0 > 1, !m.any(box.x0, box.y1 - 1, box.x1, box.y1) { box.y1 -= 1 }
    }
}
