import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Remove Background (SPEC "Brand Kit (API 3)") — runs entirely in the app.
///
/// A near-uniform border (typical logo output on a plain background) is colour-keyed: the background
/// is flood-filled from the edges, and the soft zone around the mark (anti-aliasing, glows, drop
/// shadows) gets GIMP-style "colour to alpha" so it stays a translucent version of itself instead of a
/// fringe. Regions inside the mark that happen to match the background aren't connected to the border,
/// so they're kept. Anything else goes through Vision's foreground instance mask.
enum BackgroundRemover {
    enum Method: String, Sendable {
        case colorkey, vision
        var label: String { self == .colorkey ? "Colour key" : "Subject mask" }
    }

    struct Output: Sendable {
        var png: Data
        var method: Method
        var width: Int
        var height: Int
    }

    enum Failure: LocalizedError {
        case unreadable, alreadyTransparent, noSubject, encode
        var errorDescription: String? {
            switch self {
            case .unreadable: "The image couldn't be read."
            case .alreadyTransparent: "This image already has a transparent background."
            case .noSubject: "Couldn't find a subject to cut out."
            case .encode: "Couldn't write the cutout."
            }
        }
    }

    /// Decodes `url`, removes its background and returns the RGBA PNG. Slow-ish (≈0.1–1 s): call off the main actor.
    nonisolated static func run(url: URL) throws -> Output {
        guard let cg = loadImage(url) else { throw Failure.unreadable }
        var buf = try RGBABuffer(cg)
        if buf.borderTransparency > 0.5 { throw Failure.alreadyTransparent }
        var method: Method = .vision
        if let key = buf.uniformBorderKey() {
            var keyed = buf
            keyed.colorKey(key)
            // A fitted gradient that leaves a large semi-transparent halo (a busy vignette the fit
            // couldn't follow) is worse than the subject mask, so only keep it when the edge is crisp.
            if key.surface == nil || keyed.softFraction < 0.06 {
                buf = keyed
                method = .colorkey
            }
        }
        if method == .vision {
            try buf.applyVisionMask(cg)
            method = .vision
        }
        guard let png = buf.pngData() else { throw Failure.encode }
        return Output(png: png, method: method, width: buf.width, height: buf.height)
    }

    /// True when the image has pixels that are noticeably see-through (checked on a small thumbnail).
    nonisolated static func hasTransparency(_ path: String) -> Bool {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return false }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 160]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return false }
        switch cg.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }
        guard let buf = try? RGBABuffer(cg) else { return false }
        var clear = 0
        for i in stride(from: 3, to: buf.px.count, by: 4) where buf.px[i] < 250 { clear += 1 }
        return clear * 100 >= buf.width * buf.height  // ≥ 1 %
    }

    /// A downsampled copy cropped to its visible pixels (alpha > 4 %), as the server trims `mark.png` —
    /// so the kit sheet's preview places the mark the way the kit will. Opaque images come back whole.
    nonisolated static func trimmedThumbnail(_ path: String, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPixel]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
              let buf = try? RGBABuffer(cg) else { return nil }
        var minX = buf.width, minY = buf.height, maxX = -1, maxY = -1
        for y in 0..<buf.height {
            for x in 0..<buf.width where buf.px[(y * buf.width + x) * 4 + 3] > 10 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX else { return cg }
        return cg.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)) ?? cg
    }

    /// Full-resolution decode with EXIF orientation applied.
    nonisolated static func loadImage(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h),
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

/// 8-bit sRGB pixels with straight (un-premultiplied) alpha while we work on them.
private struct RGBABuffer {
    let width: Int
    let height: Int
    var px: [UInt8]

    struct Key {
        var color: (Float, Float, Float)
        /// Per-channel noise allowance measured on the border.
        var noise: Float
        /// Smooth background (vignette / soft gradient): per channel, coefficients of
        /// [1, u, v, u², uv, v²] over u = x/w − ½, v = y/h − ½. Nil = flat `color`.
        var surface: [[Float]]? = nil

        /// The background colour expected at pixel (x, y) of a `w`×`h` image.
        @inline(__always)
        func color(x: Int, y: Int, w: Int, h: Int) -> (Float, Float, Float) {
            guard let s = surface else { return color }
            let f = Key.features(x: x, y: y, w: w, h: h)
            func eval(_ c: [Float]) -> Float { min(255, max(0, zip(c, f).reduce(0) { $0 + $1.0 * $1.1 })) }
            return (eval(s[0]), eval(s[1]), eval(s[2]))
        }

        @inline(__always)
        static func features(x: Int, y: Int, w: Int, h: Int) -> [Float] {
            let u = Float(x) / Float(max(1, w)) - 0.5, v = Float(y) / Float(max(1, h)) - 0.5
            return [1, u, v, u * u, u * v, v * v]
        }

        /// The flat key for colour-to-alpha at one pixel.
        func at(_ i: Int, w: Int, h: Int) -> Key {
            surface == nil ? self : Key(color: color(x: i % w, y: i / w, w: w, h: h), noise: noise)
        }
    }

    init(_ cg: CGImage) throws {
        width = cg.width
        height = cg.height
        px = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ok = px.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { throw BackgroundRemover.Failure.unreadable }
        // Un-premultiply so colour maths sees the real colours.
        for i in stride(from: 0, to: px.count, by: 4) {
            let a = px[i + 3]
            guard a > 0, a < 255 else { continue }
            for c in 0..<3 { px[i + c] = UInt8(min(255, Int(px[i + c]) * 255 / Int(a))) }
        }
    }

    /// Indices of a 2-px ring around the image.
    var borderIndices: [Int] {
        var out: [Int] = []
        let ring = min(2, width / 2, height / 2)
        for y in 0..<height {
            let edgeRow = y < ring || y >= height - ring
            for x in 0..<width where edgeRow || x < ring || x >= width - ring {
                out.append(y * width + x)
            }
        }
        return out
    }

    /// Share of pixels that are neither clear nor solid (alpha 5–95 %).
    var softFraction: Double {
        var soft = 0
        for i in Swift.stride(from: 3, to: px.count, by: 4) where px[i] > 12 && px[i] < 242 { soft += 1 }
        return Double(soft) / Double(max(1, width * height))
    }

    var borderTransparency: Double {
        let idx = borderIndices
        guard !idx.isEmpty else { return 0 }
        return Double(idx.filter { px[$0 * 4 + 3] < 128 }.count) / Double(idx.count)
    }

    /// The background colour if ≥ 90 % of the border is within a small tolerance of its median, else nil.
    func uniformBorderKey() -> Key? {
        let idx = borderIndices
        guard idx.count > 16 else { return nil }
        func median(_ c: Int) -> Float {
            var hist = [Int](repeating: 0, count: 256)
            for i in idx { hist[Int(px[i * 4 + c])] += 1 }
            var acc = 0
            for v in 0..<256 {
                acc += hist[v]
                if acc * 2 >= idx.count { return Float(v) }
            }
            return 0
        }
        let m = (median(0), median(1), median(2))
        // Noise = 90th percentile of the largest channel deviation among the border pixels.
        var devs = idx.map { i -> Float in
            max(abs(Float(px[i * 4]) - m.0), abs(Float(px[i * 4 + 1]) - m.1), abs(Float(px[i * 4 + 2]) - m.2))
        }
        devs.sort()
        let noise = max(4, devs[devs.count * 9 / 10] + 2)
        if noise <= 18, Double(devs.filter { $0 <= noise * 2 }.count) >= Double(idx.count) * 0.9 {
            return Key(color: m, noise: noise)
        }
        return smoothBorderKey()
    }

    /// Logo generators often put the mark on a soft vignette or gradient rather than a flat colour.
    /// Fits a smooth quadratic background to an 8-px border band (least squares, refit once without
    /// outliers) and accepts it when ≥ 90 % of the band sits within the noise allowance of the fit.
    func smoothBorderKey() -> Key? {
        let band = min(8, width / 4, height / 4)
        guard band >= 2 else { return nil }
        var idx: [Int] = []
        for y in 0..<height {
            let edgeRow = y < band || y >= height - band
            for x in Swift.stride(from: 0, to: width, by: edgeRow ? 2 : 1) where edgeRow || x < band || x >= width - band {
                idx.append(y * width + x)
            }
        }
        guard idx.count > 64 else { return nil }
        let feats = idx.map { Key.features(x: $0 % width, y: $0 / width, w: width, h: height) }

        func fit(_ use: [Bool]) -> [[Float]]? {
            var coeffs: [[Float]] = []
            for ch in 0..<3 {
                // Normal equations (6×6) for this channel.
                var a = [[Double]](repeating: [Double](repeating: 0, count: 7), count: 6)
                for (j, i) in idx.enumerated() where use[j] {
                    let f = feats[j], c = Double(px[i * 4 + ch])
                    for r in 0..<6 {
                        for k in 0..<6 { a[r][k] += Double(f[r] * f[k]) }
                        a[r][6] += Double(f[r]) * c
                    }
                }
                for r in 0..<6 { a[r][r] += 1e-6 }  // keep it solvable when the band is thin
                // Gaussian elimination with partial pivoting.
                for col in 0..<6 {
                    guard let piv = (col..<6).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }),
                          abs(a[piv][col]) > 1e-12 else { return nil }
                    a.swapAt(col, piv)
                    for r in 0..<6 where r != col {
                        let m = a[r][col] / a[col][col]
                        for k in col..<7 { a[r][k] -= m * a[col][k] }
                    }
                }
                coeffs.append((0..<6).map { Float(a[$0][6] / a[$0][$0]) })
            }
            return coeffs
        }
        func deviations(_ s: [[Float]]) -> [Float] {
            idx.enumerated().map { j, i in
                let f = feats[j]
                return (0..<3).map { ch in
                    abs(Float(px[i * 4 + ch]) - zip(s[ch], f).reduce(0) { $0 + $1.0 * $1.1 })
                }.max()!
            }
        }
        guard var surface = fit([Bool](repeating: true, count: idx.count)) else { return nil }
        var devs = deviations(surface)
        let rough = devs.sorted()[devs.count * 3 / 4]
        if let refit = fit(devs.map { $0 <= max(6, rough * 3) }) {
            surface = refit
            devs = deviations(surface)
        }
        let sorted = devs.sorted()
        let noise = max(4, sorted[sorted.count * 9 / 10] + 2)
        guard noise <= 18, Double(devs.filter { $0 <= noise * 2 }.count) >= Double(devs.count) * 0.9 else { return nil }
        var key = Key(color: (0, 0, 0), noise: noise, surface: surface)
        key.color = key.color(x: width / 2, y: height / 2, w: width, h: height)
        return key
    }

    /// GIMP-style colour-to-alpha: the least opacity at which some colour over the key gives `c`
    /// (after allowing for the border's noise).
    @inline(__always)
    static func keyAlpha(_ c: (Float, Float, Float), _ key: Key) -> Float {
        var a: Float = 0
        for (v, k) in [(c.0, key.color.0), (c.1, key.color.1), (c.2, key.color.2)] {
            let diff = abs(v - k) - key.noise
            guard diff > 0 else { continue }
            let range = (v > k ? 255 - k : k) - key.noise
            a = max(a, range > 1 ? diff / range : 1)
        }
        return min(a, 1)
    }

    func color(_ i: Int) -> (Float, Float, Float) {
        (Float(px[i * 4]), Float(px[i * 4 + 1]), Float(px[i * 4 + 2]))
    }

    mutating func colorKey(_ key: Key) {
        let n = width * height
        var alpha = [Float](repeating: 0, count: n)
        for i in 0..<n { alpha[i] = Self.keyAlpha(color(i), key.at(i, w: width, h: height)) }

        // Region grow from the border: background (≈ key) plus the soft zone around the mark. Moving
        // inward, opacity may only rise (with a little slack), so after crossing a faint stroke we don't
        // flood into the bg-coloured hole on its other side; anything near-opaque stops the fill.
        let clearBelow: Float = 0.04, solidFrom: Float = 0.82, slack: Float = 0.08
        var inFill = [Bool](repeating: false, count: n)
        var queue: [Int] = []
        queue.reserveCapacity(n / 4)
        for i in borderIndices where alpha[i] < solidFrom && !inFill[i] {
            inFill[i] = true
            queue.append(i)
        }
        var head = 0
        while head < queue.count {
            let p = queue[head]
            head += 1
            let x = p % width, y = p / width
            let ap = alpha[p]
            for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                let nx = x + dx, ny = y + dy
                guard nx >= 0, ny >= 0, nx < width, ny < height else { continue }
                let q = ny * width + nx
                guard !inFill[q] else { continue }
                let aq = alpha[q]
                if aq < solidFrom && (aq <= clearBelow || aq >= ap - slack) {
                    inFill[q] = true
                    queue.append(q)
                }
            }
        }

        let out = unblend(key, inFill: inFill, keyAlpha: alpha, clearBelow: clearBelow, solidFrom: solidFrom)

        // Feather any remaining hard 0 → 1 steps (where the mark meets the background without an
        // anti-aliased ramp) into a ~1 px edge.
        var feathered = out
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                var lo: Float = 1, hi: Float = 0, sum: Float = 0
                for dy in -1...1 {
                    for dx in -1...1 {
                        let v = out[i + dy * width + dx]
                        lo = min(lo, v); hi = max(hi, v); sum += v
                    }
                }
                if hi - lo > 0.9 { feathered[i] = (out[i] * 2 + sum) / 11 }
            }
        }
        for i in 0..<n {
            px[i * 4 + 3] = UInt8((feathered[i] * Float(px[i * 4 + 3])).rounded())
        }
    }

    /// Turns the soft zone (and the 2-px rim just inside the mark) into translucent foreground: the
    /// key colour is un-blended, colour = K + (C − K) / α, so glows and anti-aliasing keep the mark's
    /// colour instead of leaving a dark or light outline on other backgrounds (or in a traced SVG).
    ///
    /// α = colour-to-alpha of the pixel, normalised by the colour-to-alpha of the nearby solid mark
    /// (mean within ~1/16 of the image) — i.e. "how far from the key toward the local foreground" — so
    /// the soft zone meets the mark at exactly 1. Far from any solid pixel it uses the whole mark's mean.
    /// Returns the alpha map (0 background, 1 mark).
    private mutating func unblend(_ key: Key, inFill: [Bool], keyAlpha alpha: [Float],
                                  clearBelow: Float, solidFrom: Float) -> [Float] {
        let w = width, h = height, n = w * h
        // Rim: outside the fill, within 2 px of it.
        var near = inFill
        for _ in 0..<2 {
            var next = near
            for y in 0..<h {
                for x in 0..<w where !near[y * w + x] {
                    let i = y * w + x
                    if (x > 0 && near[i - 1]) || (x < w - 1 && near[i + 1])
                        || (y > 0 && near[i - w]) || (y < h - 1 && near[i + w]) { next[i] = true }
                }
            }
            near = next
        }
        // Integral image of the solid mark's colours (+ count).
        let stride = w + 1
        var sum = [Float](repeating: 0, count: stride * (h + 1) * 4)
        for y in 0..<h {
            var row: (Float, Float, Float, Float) = (0, 0, 0, 0)
            for x in 0..<w {
                let i = y * w + x
                if !near[i] {
                    let c = color(i)
                    row = (row.0 + c.0, row.1 + c.1, row.2 + c.2, row.3 + 1)
                }
                let o = ((y + 1) * stride + x + 1) * 4, up = (y * stride + x + 1) * 4
                sum[o] = sum[up] + row.0; sum[o + 1] = sum[up + 1] + row.1
                sum[o + 2] = sum[up + 2] + row.2; sum[o + 3] = sum[up + 3] + row.3
            }
        }
        func box(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ k: Int) -> Float {
            sum[(y1 * stride + x1) * 4 + k] - sum[(y0 * stride + x1) * 4 + k]
                - sum[(y1 * stride + x0) * 4 + k] + sum[(y0 * stride + x0) * 4 + k]
        }
        // Far from the mark (outer glow) use the whole mark's mean colour instead.
        let total = box(0, 0, w, h, 3)
        let globalNorm = total > 0
            ? max(0.5, Self.keyAlpha((box(0, 0, w, h, 0) / total, box(0, 0, w, h, 1) / total,
                                      box(0, 0, w, h, 2) / total), key))
            : solidFrom
        var out = [Float](repeating: 1, count: n)
        // A wide window so the normaliser changes smoothly across long glows.
        let r = max(24, min(w, h) / 16)
        for i in 0..<n where near[i] {
            if inFill[i] && alpha[i] <= clearBelow { out[i] = 0; continue }
            let local = key.at(i, w: w, h: h)  // the background colour here (varies on a vignette)
            let k = [local.color.0, local.color.1, local.color.2]
            let x = i % w, y = i / w
            let x0 = max(0, x - r), y0 = max(0, y - r), x1 = min(w, x + r + 1), y1 = min(h, y + r + 1)
            let count = box(x0, y0, x1, y1, 3)
            var norm = globalNorm
            if count > 0 {
                let f = (box(x0, y0, x1, y1, 0) / count, box(x0, y0, x1, y1, 1) / count, box(x0, y0, x1, y1, 2) / count)
                norm = max(0.5, Self.keyAlpha(f, local))
            } else if !inFill[i] {
                continue
            }
            let a = min(1, alpha[i] / norm)
            out[i] = a
            guard a < 1, a > 0 else { continue }
            for ch in 0..<3 {
                let v = Float(px[i * 4 + ch])
                px[i * 4 + ch] = UInt8(max(0, min(255, (k[ch] + (v - k[ch]) / a).rounded())))
            }
        }
        return out
    }

    /// Vision's foreground instance mask (all instances), scaled to the image, as the alpha channel.
    mutating func applyVisionMask(_ cg: CGImage) throws {
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        let request = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([request])
        guard let obs = request.results?.first, !obs.allInstances.isEmpty else {
            throw BackgroundRemover.Failure.noSubject
        }
        let mask = try obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler)
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask),
              CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent32Float else {
            throw BackgroundRemover.Failure.noSubject
        }
        let mw = CVPixelBufferGetWidth(mask), mh = CVPixelBufferGetHeight(mask)
        let stride = CVPixelBufferGetBytesPerRow(mask) / MemoryLayout<Float>.size
        let m = base.assumingMemoryBound(to: Float.self)
        let n = width * height
        var alpha = [Float](repeating: 0, count: n)
        for y in 0..<height {
            let my = min(mh - 1, y * mh / height)
            for x in 0..<width {
                let mx = min(mw - 1, x * mw / width)
                // A touch more contrast: Vision's soft edge runs about a pixel into the background.
                alpha[y * width + x] = max(0, min(1, (m[my * stride + mx] - 0.06) / 0.88))
            }
        }
        decontaminateEdges(alpha)
        for i in 0..<n { px[i * 4 + 3] = UInt8((Float(px[i * 4 + 3]) * alpha[i]).rounded()) }
    }

    /// Removes background colour bleeding into semi-transparent edge pixels: each one is un-mixed
    /// against the average background colour nearby (C = a·F + (1−a)·B → F), then nudged toward the
    /// nearby solid foreground so noise doesn't blow up where a is small.
    mutating func decontaminateEdges(_ alpha: [Float], radius r: Int = 4) {
        let w = width, h = height
        // Integral images of colour sums + counts for "clear" (a < 0.05) and "solid" (a > 0.95) pixels.
        let stride = w + 1
        var bg = [Float](repeating: 0, count: stride * (h + 1) * 4)
        var fg = bg
        for y in 0..<h {
            var rowBg: (Float, Float, Float, Float) = (0, 0, 0, 0), rowFg = rowBg
            for x in 0..<w {
                let i = y * w + x, a = alpha[i]
                let c = (Float(px[i * 4]), Float(px[i * 4 + 1]), Float(px[i * 4 + 2]))
                if a < 0.05 { rowBg = (rowBg.0 + c.0, rowBg.1 + c.1, rowBg.2 + c.2, rowBg.3 + 1) }
                if a > 0.95 { rowFg = (rowFg.0 + c.0, rowFg.1 + c.1, rowFg.2 + c.2, rowFg.3 + 1) }
                let o = ((y + 1) * stride + x + 1) * 4, up = (y * stride + x + 1) * 4
                bg[o] = bg[up] + rowBg.0; bg[o + 1] = bg[up + 1] + rowBg.1
                bg[o + 2] = bg[up + 2] + rowBg.2; bg[o + 3] = bg[up + 3] + rowBg.3
                fg[o] = fg[up] + rowFg.0; fg[o + 1] = fg[up + 1] + rowFg.1
                fg[o + 2] = fg[up + 2] + rowFg.2; fg[o + 3] = fg[up + 3] + rowFg.3
            }
        }
        func box(_ t: [Float], _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ k: Int) -> Float {
            t[(y1 * stride + x1) * 4 + k] - t[(y0 * stride + x1) * 4 + k]
                - t[(y1 * stride + x0) * 4 + k] + t[(y0 * stride + x0) * 4 + k]
        }
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x, a = alpha[i]
                guard a >= 0.05, a <= 0.95 else { continue }
                let x0 = max(0, x - r), y0 = max(0, y - r), x1 = min(w, x + r + 1), y1 = min(h, y + r + 1)
                let nb = box(bg, x0, y0, x1, y1, 3), nf = box(fg, x0, y0, x1, y1, 3)
                guard nb > 0 else { continue }
                for ch in 0..<3 {
                    let b = box(bg, x0, y0, x1, y1, ch) / nb
                    var f = (Float(px[i * 4 + ch]) - (1 - a) * b) / a
                    if nf > 0 { f = f * a + (box(fg, x0, y0, x1, y1, ch) / nf) * (1 - a) }
                    px[i * 4 + ch] = UInt8(max(0, min(255, f.rounded())))
                }
            }
        }
    }

    func pngData() -> Data? {
        // Premultiply for CoreGraphics; the PNG encoder writes straight alpha.
        var pre = px
        for i in stride(from: 0, to: pre.count, by: 4) {
            let a = Int(pre[i + 3])
            guard a < 255 else { continue }
            for c in 0..<3 { pre[i + c] = UInt8((Int(pre[i + c]) * a + 127) / 255) }
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(pre) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
