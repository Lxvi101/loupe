// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Every PNG loupe writes is in one colour space: sRGB by default (out-of-gamut
/// Display P3 values clipped), Display P3 with `--color-space p3`. The
/// simulator draws in Display P3 and the Mac in sRGB; without this, tools that
/// ignore ICC profiles showed simulator renders washed out, and pixel
/// comparisons mixed two spaces.
enum PNGColor {
    /// `--color-space srgb|p3` (default srgb).
    nonisolated(unsafe) static var space = "srgb"

    static var cgSpace: CGColorSpace {
        CGColorSpace(name: space == "p3" ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
    }

    /// The PNG converted (colour-matched) into `space` and tagged with it.
    static func normalize(_ data: Data) -> Data {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return data }
        if let s = img.colorSpace?.name as String?, s == (cgSpace.name as String?) { return data }
        let (w, h) = (img.width, img.height)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cgSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return data }
        ctx.interpolationQuality = .none
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { return data }
        let dst = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(dst, UTType.png.identifier as CFString, 1, nil) else { return data }
        CGImageDestinationAddImage(d, out, nil)
        guard CGImageDestinationFinalize(d) else { return data }
        return dst as Data
    }
}
