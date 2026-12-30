import MCSearch
import CoreGraphics
import Vision

// AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).

/// The two things the index does with a capture's pixels: hash its strips
/// (`PixelTiles`) and read a part of it with Vision (the engine
/// `WindowPage.read` is given). Nothing here keeps a pixel or a word.
package enum VisionReader {
    /// The capture's strip hashes, straight from its pixel buffer when it is
    /// 32-bit (any channel order), else from a 32-bit copy.
    static func tiles(of image: CGImage) -> PixelTiles? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        if image.bitsPerPixel == 32, image.bitsPerComponent == 8,
           let data = image.dataProvider?.data, let base = CFDataGetBytePtr(data),
           CFDataGetLength(data) >= image.bytesPerRow * (h - 1) + w * 4 {
            return PixelTiles(pixels: UnsafeRawPointer(base), width: w, height: h, bytesPerRow: image.bytesPerRow)
        }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        return pixels.withUnsafeMutableBytes { buf -> PixelTiles? in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return PixelTiles(pixels: buf.baseAddress!, width: w, height: h, bytesPerRow: w * 4)
        }
    }

    /// Vision's lines in `sample` of `image`, in the sample's own pixels
    /// (top-left origin). Accurate recognition: on a 2× page it kept
    /// 95–99% of the words, and the same page shrunk to 1× lost a third. A
    /// window on a 1× display is still read at 1×, as it is drawn there:
    /// ScreenCaptureKit pads rather than enlarges it.
    static func recognise(
        _ image: CGImage, in sample: PixelRect, languageCorrection: Bool = false
    ) -> Result<[FoundLine], ReadFault> {
        guard let crop = image.cropping(to: CGRect(x: sample.x, y: sample.y, width: sample.w, height: sample.h)) else {
            return .failure(ReadFault(reason: "could not crop the capture"))
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Correction depends on surrounding lines. Reading just a changed
        // strip must preserve the same paths and versions after a scroll.
        request.usesLanguageCorrection = languageCorrection
        request.recognitionLanguages = ["en-US"]
        request.minimumTextHeight = 0
        do {
            try VNImageRequestHandler(cgImage: crop, options: [:]).perform([request])
        } catch {
            return .failure(ReadFault(reason: error.localizedDescription))
        }
        let w = Double(crop.width), h = Double(crop.height)
        return .success((request.results ?? []).compactMap { o -> FoundLine? in
            guard let best = o.topCandidates(1).first else { return nil }
            let b = o.boundingBox
            let x0 = Int((b.minX * w).rounded(.down)), x1 = Int((b.maxX * w).rounded(.up))
            let y0 = Int(((1 - b.maxY) * h).rounded(.down)), y1 = Int(((1 - b.minY) * h).rounded(.up))
            return FoundLine(rect: PixelRect(x: x0, y: y0, w: max(1, x1 - x0), h: max(1, y1 - y0)),
                             text: best.string, confidence: best.confidence)
        })
    }

    // MARK: - A whole picture's text

    /// Every line Vision reads off `image`, in reading order. The index
    /// itself reads only what changed (`WindowPage`); this reads a window
    /// saved for later (`LaterCapture`) whole.
    package static func recognise(_ image: CGImage) -> [String] {
        let whole = PixelRect(x: 0, y: 0, w: image.width, h: image.height)
        guard case .success(let lines) = recognise(image, in: whole, languageCorrection: true) else { return [] }
        let w = Double(image.width), h = Double(image.height)
        // Back to Vision's normalised bottom-left boxes, which the reading
        // order is defined on.
        return TextSearch.readingOrder(lines.map { line in
            (CGRect(x: Double(line.rect.x) / w, y: 1 - Double(line.rect.bottom) / h,
                    width: Double(line.rect.w) / w, height: Double(line.rect.h) / h), line.text)
        })
    }
}

extension WindowPage {
    /// A first look, or a resized window, needs a whole read. Incremental
    /// looks have their own, smaller budget. Pixels never escape this call.
    package mutating func read(_ image: CGImage, budget: Int, fullBudget: Int) -> GlanceWork? {
        guard let tiles = VisionReader.tiles(of: image) else { return nil }
        let fresh = observe(tiles, at: Date()) == nil
        return read(budget: fresh ? max(budget, fullBudget) : budget, at: Date()) { sample in
            VisionReader.recognise(image, in: sample)
        }
    }
}
