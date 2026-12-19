#!/usr/bin/env swift
// Generates a high-resolution 1024x1024 macOS app icon (iconset) for Slipstream.app
// featuring a translucent glowing six-lobed cyan-blue orb + precision pointer mark.
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output.iconset>\n", stderr)
    exit(1)
}

let iconsetPath = CommandLine.arguments[1]
let fm = FileManager.default
try? fm.removeItem(atPath: iconsetPath)
try fm.createDirectory(atPath: iconsetPath, withIntermediateDirectories: true)

func renderIcon(size px: Int) -> Data? {
    let s = CGFloat(px)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)

    let cs = CGColorSpaceCreateDeviceRGB()

    // macOS squircle background inset (matches Apple HIG 1024 icon geometry)
    let inset = s * 0.097
    let bgRect = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let corner = bgRect.width * 0.2237
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: corner, cornerHeight: corner, transform: nil)

    // Subtle outer drop shadow
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.018), blur: s * 0.045, color: CGColor(colorSpace: cs, components: [0, 0.04, 0.12, 0.45])!)
    cg.addPath(bgPath)
    cg.setFillColor(CGColor(colorSpace: cs, components: [0.05, 0.09, 0.16, 1.0])!)
    cg.fillPath()
    cg.restoreGState()

    // Clip to squircle
    cg.saveGState()
    cg.addPath(bgPath)
    cg.clip()

    // Rich deep obsidian-to-midnight-sapphire gradient
    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(colorSpace: cs, components: [0.08, 0.16, 0.28, 1.0])!,
            CGColor(colorSpace: cs, components: [0.04, 0.08, 0.15, 1.0])!,
            CGColor(colorSpace: cs, components: [0.02, 0.04, 0.09, 1.0])!
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    cg.drawLinearGradient(bgGrad, start: CGPoint(x: s * 0.5, y: s * 0.92), end: CGPoint(x: s * 0.5, y: s * 0.08), options: [])

    // Ambient radial cyan-blue aura behind orb
    let center = CGPoint(x: s * 0.5, y: s * 0.5)
    let auraGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(colorSpace: cs, components: [0.22, 0.74, 0.97, 0.55])!,
            CGColor(colorSpace: cs, components: [0.15, 0.39, 0.92, 0.25])!,
            CGColor(colorSpace: cs, components: [0.05, 0.12, 0.30, 0.0])!
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    cg.drawRadialGradient(auraGrad, startCenter: center, startRadius: 0, endCenter: center, endRadius: s * 0.44, options: [])

    // Six-lobed translucent glowing Slipstream orb
    let orbRadius = s * 0.275
    let lobeAmp = s * 0.028
    let orbPath = CGMutablePath()
    let steps = 180
    for i in 0...steps {
        let theta = (CGFloat(i) / CGFloat(steps)) * 2.0 * .pi
        let r = orbRadius + lobeAmp * cos(6.0 * theta)
        let pt = CGPoint(x: center.x + r * cos(theta), y: center.y + r * sin(theta))
        if i == 0 { orbPath.move(to: pt) } else { orbPath.addLine(to: pt) }
    }
    orbPath.closeSubpath()

    cg.saveGState()
    cg.addPath(orbPath)
    cg.clip()
    let orbGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(colorSpace: cs, components: [0.85, 0.97, 1.0, 0.98])!,
            CGColor(colorSpace: cs, components: [0.35, 0.82, 0.99, 0.96])!,
            CGColor(colorSpace: cs, components: [0.15, 0.45, 0.94, 0.96])!,
            CGColor(colorSpace: cs, components: [0.18, 0.28, 0.72, 0.95])!
        ] as CFArray,
        locations: [0.0, 0.32, 0.72, 1.0]
    )!
    cg.drawRadialGradient(
        orbGrad,
        startCenter: CGPoint(x: center.x - s * 0.07, y: center.y + s * 0.09),
        startRadius: s * 0.02,
        endCenter: center,
        endRadius: orbRadius * 1.25,
        options: [.drawsAfterEndLocation]
    )
    cg.restoreGState()

    // Crisp luminous cyan-white rim on the six-lobed orb
    cg.addPath(orbPath)
    cg.setStrokeColor(CGColor(colorSpace: cs, components: [0.76, 0.95, 1.0, 0.85])!)
    cg.setLineWidth(max(1.0, s * 0.012))
    cg.strokePath()

    // Precision white Slipstream cursor arrow centred slightly right-down
    let ptr = CGMutablePath()
    let ox = center.x - s * 0.065
    let oy = center.y + s * 0.115
    ptr.move(to: CGPoint(x: ox, y: oy))                                  // tip
    ptr.addLine(to: CGPoint(x: ox, y: oy - s * 0.245))                   // left stem
    ptr.addLine(to: CGPoint(x: ox + s * 0.062, y: oy - s * 0.185))       // inner notch
    ptr.addLine(to: CGPoint(x: ox + s * 0.115, y: oy - s * 0.270))       // tail left
    ptr.addLine(to: CGPoint(x: ox + s * 0.152, y: oy - s * 0.248))       // tail right
    ptr.addLine(to: CGPoint(x: ox + s * 0.100, y: oy - s * 0.163))       // inner wing
    ptr.addLine(to: CGPoint(x: ox + s * 0.185, y: oy - s * 0.163))       // right wing
    ptr.closeSubpath()

    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.028, color: CGColor(colorSpace: cs, components: [0.02, 0.12, 0.35, 0.65])!)
    cg.addPath(ptr)
    cg.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 0.98])!)
    cg.fillPath()
    cg.restoreGState()

    // Subtle glass rim highlight on squircle border
    cg.addPath(bgPath)
    cg.setStrokeColor(CGColor(colorSpace: cs, components: [0.55, 0.85, 1.0, 0.28])!)
    cg.setLineWidth(max(1.0, s * 0.01))
    cg.strokePath()

    cg.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in specs {
    guard let data = renderIcon(size: px) else {
        fputs("Failed to render \(name)\n", stderr)
        exit(1)
    }
    try data.write(to: URL(fileURLWithPath: "\(iconsetPath)/\(name)"))
}
print("Generated iconset at \(iconsetPath)")
