import AppKit
import ImageIO
import UniformTypeIdentifiers

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let navy = CGColor(red: 0.09, green: 0.15, blue: 0.24, alpha: 1)
let teal = CGColor(red: 0.43, green: 0.87, blue: 0.83, alpha: 1)
let light = CGColor(red: 0.92, green: 0.98, blue: 1, alpha: 1)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let factor = CGFloat(pixels) / 128
        ctx.scaleBy(x: factor, y: factor)
        func rounded(_ rect: CGRect, _ radius: CGFloat, _ color: CGColor) {
            ctx.setFillColor(color)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.fillPath()
        }
        rounded(CGRect(x: 7, y: 7, width: 114, height: 114), 25, navy)
        rounded(CGRect(x: 41, y: 55, width: 66, height: 45), 5, teal)
        rounded(CGRect(x: 46, y: 62, width: 56, height: 33), 2, navy)
        rounded(CGRect(x: 72, y: 48, width: 6, height: 9), 1, teal)
        rounded(CGRect(x: 63, y: 46, width: 24, height: 3), 1, teal)
        rounded(CGRect(x: 20, y: 35, width: 49, height: 38), 5, navy)
        rounded(CGRect(x: 22, y: 37, width: 45, height: 33), 4, light)
        rounded(CGRect(x: 26, y: 41, width: 37, height: 25), 1, navy)
        rounded(CGRect(x: 17, y: 32, width: 55, height: 4), 2, light)
        let suffix = scale == 2 ? "@2x" : ""
        let url = directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(dest))
    }
}
