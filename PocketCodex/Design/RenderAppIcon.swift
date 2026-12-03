import AppKit
import CoreGraphics

let destination = CommandLine.arguments[1]
let dimension = 1024
let colorSpace = CGColorSpaceCreateDeviceRGB()
func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: colorSpace, components: [red / 255, green / 255, blue / 255, alpha])!
}
for variant in ["default", "dark", "tinted"] {
    let context = CGContext(data: nil, width: dimension, height: dimension, bitsPerComponent: 8,
        bytesPerRow: dimension * 4, space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let colors: [CGColor]
    if variant == "dark" { colors = [color(38, 34, 65), color(20, 19, 32), color(13, 13, 20)] }
    else if variant == "tinted" { colors = [color(44, 44, 48), color(30, 30, 34), color(17, 17, 21)] }
    else { colors = [color(121, 103, 241), color(77, 54, 189), color(36, 27, 80)] }
    let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0, 0.52, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 1024), end: CGPoint(x: 1024, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    if variant != "tinted" {
        let glow = CGGradient(colorsSpace: colorSpace,
            colors: [color(198, 188, 255, alpha: variant == "dark" ? 0.08 : 0.2), color(198, 188, 255, alpha: 0)] as CFArray,
            locations: [0, 1])!
        context.drawRadialGradient(glow, startCenter: CGPoint(x: 184, y: 962), startRadius: 0,
            endCenter: CGPoint(x: 184, y: 962), endRadius: 920, options: [.drawsAfterEndLocation])
    }
    context.translateBy(x: 512, y: 512)
    context.scaleBy(x: 1.12, y: 1.12)
    context.translateBy(x: -512, y: -512)
    context.setLineWidth(64)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.setShadow(offset: CGSize(width: 0, height: -8), blur: 12, color: color(23, 17, 47, alpha: 0.22))
    context.setStrokeColor(variant == "tinted" ? color(244, 244, 246) : color(255, 255, 255))
    context.move(to: CGPoint(x: 300, y: 690))
    context.addLine(to: CGPoint(x: 490, y: 512))
    context.addLine(to: CGPoint(x: 300, y: 334))
    context.strokePath()
    context.setStrokeColor(variant == "tinted" ? color(244, 244, 246) : color(212, 204, 255))
    context.move(to: CGPoint(x: 575, y: 340))
    context.addLine(to: CGPoint(x: 735, y: 340))
    context.strokePath()
    let representation = NSBitmapImageRep(cgImage: context.makeImage()!)
    let filename = variant == "default" ? "AppIcon.png" : "AppIcon-\(variant).png"
    try representation.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: destination).appendingPathComponent(filename))
}
