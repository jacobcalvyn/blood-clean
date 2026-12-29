#!/usr/bin/env swift
// Generates the native macOS AppIcon.icns (and optional preview sheet) for Blood Clean.
// Uses only built-in macOS frameworks (AppKit, CoreGraphics, SwiftUI) and /usr/bin/iconutil.
//
// Usage:
//   swift scripts/generate_icon.swift [--out assets/AppIcon.icns] [--preview path/to/preview.png]

import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - CLI Parsing

var outIcnsPath = "assets/AppIcon.icns"
var previewPath: String? = nil

var argIdx = 1
let args = CommandLine.arguments
while argIdx < args.count {
    let arg = args[argIdx]
    if arg == "--out", argIdx + 1 < args.count {
        outIcnsPath = args[argIdx + 1]
        argIdx += 2
    } else if arg == "--preview", argIdx + 1 < args.count {
        previewPath = args[argIdx + 1]
        argIdx += 2
    } else {
        argIdx += 1
    }
}

// MARK: - Color Helpers (sRGB calibrated to Blood `ui.tokens`)

let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func srgb(_ hex: UInt32, _ alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(colorSpace: srgbSpace, components: [r, g, b, alpha])!
}

func makeGradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    let colors = stops.map { $0.1 } as CFArray
    let locs = stops.map { $0.0 }
    return CGGradient(colorsSpace: srgbSpace, colors: colors, locations: locs)!
}

// MARK: - Apple HIG Continuous Squircle Path

/// Exact Apple macOS continuous squircle path matching the 824x824 macOS icon grid
/// (22.37% continuous corner radius = 184.4pt, identical to Finder/Safari/Activity Monitor).
func makeAppleSquirclePath(rect: CGRect) -> CGPath {
    let cornerRadius = rect.width * 0.2237
    return RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .path(in: rect)
        .cgPath
}

/// Symmetrical sculpted droplet centered at `center` with given `width` and `height` (Y-up coords).
func makeDropletPath(center: CGPoint, width: CGFloat, height: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let topY = center.y + height * 0.52
    let botY = center.y - height * 0.48
    let bellyY = center.y - height * 0.14
    let halfW = width * 0.5

    path.move(to: CGPoint(x: center.x, y: topY))
    path.addCurve(
        to: CGPoint(x: center.x + halfW, y: bellyY),
        control1: CGPoint(x: center.x + halfW * 0.16, y: topY - height * 0.17),
        control2: CGPoint(x: center.x + halfW, y: center.y + height * 0.15)
    )
    path.addCurve(
        to: CGPoint(x: center.x, y: botY),
        control1: CGPoint(x: center.x + halfW, y: botY + height * 0.11),
        control2: CGPoint(x: center.x + halfW * 0.55, y: botY)
    )
    path.addCurve(
        to: CGPoint(x: center.x - halfW, y: bellyY),
        control1: CGPoint(x: center.x - halfW * 0.55, y: botY),
        control2: CGPoint(x: center.x - halfW, y: botY + height * 0.11)
    )
    path.addCurve(
        to: CGPoint(x: center.x, y: topY),
        control1: CGPoint(x: center.x - halfW, y: center.y + height * 0.15),
        control2: CGPoint(x: center.x - halfW * 0.16, y: topY - height * 0.17)
    )
    path.closeSubpath()
    return path
}

// MARK: - Master 1024x1024 Icon Renderer

func renderMasterIcon(size: Int = 1024) -> CGImage {
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: srgbSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let scale = CGFloat(size) / 1024.0
    ctx.scaleBy(x: scale, y: scale)

    // Apple HIG macOS icon tile: 824x824 centered inside 1024x1024 transparent canvas
    let tileRect = CGRect(x: 100.0, y: 100.0, width: 824.0, height: 824.0)
    let tilePath = makeAppleSquirclePath(rect: tileRect)
    let center = CGPoint(x: 512.0, y: 512.0)

    // 1. Authentic macOS Dock drop shadows (layered key + tight ambient)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0.0, height: -18.0), blur: 26.0, color: srgb(0x04060A, 0.34))
    ctx.addPath(tilePath)
    ctx.setFillColor(srgb(0x13171E, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0.0, height: -4.0), blur: 8.0, color: srgb(0x04060A, 0.22))
    ctx.addPath(tilePath)
    ctx.setFillColor(srgb(0x13171E, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clipped Tile Interior (Blood Official OKLCH Steel Slate Anodized Surface)
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    // Base vertical steel-slate anodized aluminum gradient
    let baseGrad = makeGradient([
        (0.0, srgb(0x2B3340, 1.0)),
        (0.28, srgb(0x1E242D, 1.0)),
        (0.72, srgb(0x151A21, 1.0)),
        (1.0, srgb(0x0D1016, 1.0)),
    ])
    ctx.drawLinearGradient(
        baseGrad,
        start: CGPoint(x: 512.0, y: tileRect.maxY),
        end: CGPoint(x: 512.0, y: tileRect.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Smooth overhead studio illumination bloom (startRadius = 0 to prevent center cutout)
    let topLight = makeGradient([
        (0.0, srgb(0xE2ECFC, 0.10)),
        (0.45, srgb(0xA4BDDD, 0.035)),
        (1.0, srgb(0x000000, 0.0)),
    ])
    ctx.drawRadialGradient(
        topLight,
        startCenter: CGPoint(x: 512.0, y: 890.0),
        startRadius: 0.0,
        endCenter: CGPoint(x: 512.0, y: 760.0),
        endRadius: 560.0,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Subtle warm Blood Crimson ambient glow behind emblem
    let crimsonGlow = makeGradient([
        (0.0, srgb(0xDF383E, 0.16)),
        (0.55, srgb(0xC52B30, 0.05)),
        (1.0, srgb(0x000000, 0.0)),
    ])
    ctx.drawRadialGradient(
        crimsonGlow,
        startCenter: CGPoint(x: 512.0, y: 506.0),
        startRadius: 0.0,
        endCenter: CGPoint(x: 512.0, y: 506.0),
        endRadius: 340.0,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // 3. Machined APFS Disk Dial & Recessed Gauge Groove
    let ringRadius: CGFloat = 256.0
    let ringWidth: CGFloat = 58.0

    // Outer precision dial hairline
    let outerBevelR: CGFloat = 312.0
    ctx.saveGState()
    ctx.addArc(center: center, radius: outerBevelR, startAngle: 0, endAngle: 2.0 * .pi, clockwise: false)
    ctx.setStrokeColor(srgb(0xFFFFFF, 0.055))
    ctx.setLineWidth(1.8)
    ctx.strokePath()
    ctx.restoreGState()

    // Recessed circular track groove
    ctx.saveGState()
    ctx.addArc(center: center, radius: ringRadius, startAngle: 0, endAngle: 2.0 * .pi, clockwise: false)
    ctx.setStrokeColor(srgb(0x080A0F, 0.88))
    ctx.setLineWidth(ringWidth + 10.0)
    ctx.strokePath()
    ctx.restoreGState()

    // Subtle specular rim catching overhead light on lower groove wall
    ctx.saveGState()
    ctx.addArc(
        center: CGPoint(x: center.x, y: center.y - 1.5),
        radius: ringRadius + (ringWidth * 0.5) + 4.0,
        startAngle: .pi * 1.10,
        endAngle: .pi * 1.90,
        clockwise: false
    )
    ctx.setStrokeColor(srgb(0xFFFFFF, 0.10))
    ctx.setLineWidth(2.0)
    ctx.strokePath()
    ctx.restoreGState()

    // Recessed center platter face
    let innerDishR: CGFloat = 204.0
    let innerDishRect = CGRect(
        x: center.x - innerDishR,
        y: center.y - innerDishR,
        width: innerDishR * 2.0,
        height: innerDishR * 2.0
    )
    ctx.saveGState()
    ctx.addEllipse(in: innerDishRect)
    ctx.clip()
    let innerDishGrad = makeGradient([
        (0.0, srgb(0x232B36, 1.0)),
        (0.55, srgb(0x181E26, 1.0)),
        (1.0, srgb(0x11151B, 1.0)),
    ])
    ctx.drawLinearGradient(
        innerDishGrad,
        start: CGPoint(x: center.x, y: center.y + innerDishR),
        end: CGPoint(x: center.x, y: center.y - innerDishR),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // Subtle top specular highlight on center platter lip
    ctx.saveGState()
    ctx.addArc(center: center, radius: innerDishR, startAngle: .pi * 0.12, endAngle: .pi * 0.88, clockwise: false)
    ctx.setStrokeColor(srgb(0xFFFFFF, 0.12))
    ctx.setLineWidth(1.8)
    ctx.strokePath()
    ctx.restoreGState()

    // 4. Sculpted Precision Gauge Arcs (Blood Crimson + Steel Blue)
    func drawDimensionalArc(
        startDeg: CGFloat,
        endDeg: CGFloat,
        gradStops: [(CGFloat, CGColor)],
        gradStart: CGPoint,
        gradEnd: CGPoint,
        topGlossColor: CGColor,
        rimStrokeColor: CGColor
    ) {
        let startRad = startDeg * .pi / 180.0
        let endRad = endDeg * .pi / 180.0

        let rawArc = CGMutablePath()
        rawArc.addArc(center: center, radius: ringRadius, startAngle: startRad, endAngle: endRad, clockwise: false)

        let strokedArc = rawArc.copy(
            strokingWithWidth: ringWidth,
            lineCap: .round,
            lineJoin: .round,
            miterLimit: 10.0
        )

        // Contact shadow anchoring arc inside groove
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0.0, height: -8.0), blur: 15.0, color: srgb(0x030508, 0.65))
        ctx.addPath(strokedArc)
        ctx.setFillColor(gradStops[1].1)
        ctx.fillPath()
        ctx.restoreGState()

        // Main smooth directional gradient fill
        ctx.saveGState()
        ctx.addPath(strokedArc)
        ctx.clip()
        ctx.drawLinearGradient(
            makeGradient(gradStops),
            start: gradStart,
            end: gradEnd,
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )

        // Soft feathered overhead specular gloss inside top of arc (zero hard stripes)
        let glossGrad = makeGradient([
            (0.0, topGlossColor),
            (0.48, srgb(0xFFFFFF, 0.0)),
        ])
        ctx.drawLinearGradient(
            glossGrad,
            start: CGPoint(x: center.x, y: center.y + ringRadius + ringWidth * 0.5),
            end: CGPoint(x: center.x, y: center.y - ringRadius * 0.2),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )

        // Inner top-edge micro highlight via soft shadow trick
        ctx.setStrokeColor(rimStrokeColor)
        ctx.setLineWidth(2.6)
        ctx.addPath(strokedArc)
        ctx.strokePath()
        ctx.restoreGState()
    }

    // Primary Blood Crimson sweep (~230 deg)
    drawDimensionalArc(
        startDeg: 62.0,
        endDeg: 292.0,
        gradStops: [
            (0.0, srgb(0xF66D67, 1.0)),
            (0.35, srgb(0xDC383E, 1.0)),
            (0.72, srgb(0xC52B30, 1.0)),
            (1.0, srgb(0x8B171C, 1.0)),
        ],
        gradStart: CGPoint(x: 340.0, y: 790.0),
        gradEnd: CGPoint(x: 560.0, y: 230.0),
        topGlossColor: srgb(0xFFE4E2, 0.18),
        rimStrokeColor: srgb(0xFFC8C4, 0.22)
    )

    // Secondary Official Blood Steel-Blue sweep (~64 deg)
    drawDimensionalArc(
        startDeg: -34.0,
        endDeg: 28.0,
        gradStops: [
            (0.0, srgb(0xA4CAF7, 1.0)),
            (0.45, srgb(0x5294E0, 1.0)),
            (1.0, srgb(0x215DA5, 1.0)),
        ],
        gradStart: CGPoint(x: 740.0, y: 690.0),
        gradEnd: CGPoint(x: 760.0, y: 340.0),
        topGlossColor: srgb(0xF0F7FF, 0.22),
        rimStrokeColor: srgb(0xDCEBFF, 0.28)
    )

    // 5. Center Hero: Sculpted 3D Blood Crimson Droplet
    let dropCenter = CGPoint(x: center.x, y: center.y + 4.0)
    let dropPath = makeDropletPath(center: dropCenter, width: 168.0, height: 232.0)

    // Soft elevated shadow lifting droplet above inner platter
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0.0, height: -14.0), blur: 24.0, color: srgb(0x030509, 0.72))
    ctx.addPath(dropPath)
    ctx.setFillColor(srgb(0xC52B30, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Droplet sculptural body fill
    ctx.saveGState()
    ctx.addPath(dropPath)
    ctx.clip()

    // Base rich Blood Crimson vertical enamel gradient
    let dropGrad = makeGradient([
        (0.0, srgb(0xFA756F, 1.0)),
        (0.28, srgb(0xDF373D, 1.0)),
        (0.68, srgb(0xBE2429, 1.0)),
        (1.0, srgb(0x7C1015, 1.0)),
    ])
    ctx.drawLinearGradient(
        dropGrad,
        start: CGPoint(x: dropCenter.x - 32.0, y: dropCenter.y + 130.0),
        end: CGPoint(x: dropCenter.x + 24.0, y: dropCenter.y - 120.0),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Soft volumetric spherical studio highlight on upper-left shoulder (startRadius = 0)
    let dropSpec = makeGradient([
        (0.0, srgb(0xFFE0DD, 0.62)),
        (0.32, srgb(0xFA7F79, 0.26)),
        (0.75, srgb(0xDC353B, 0.05)),
        (1.0, srgb(0xD63036, 0.0)),
    ])
    ctx.drawRadialGradient(
        dropSpec,
        startCenter: CGPoint(x: dropCenter.x - 30.0, y: dropCenter.y + 6.0),
        startRadius: 0.0,
        endCenter: CGPoint(x: dropCenter.x - 14.0, y: dropCenter.y - 10.0),
        endRadius: 118.0,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Subtle luminous bottom internal caustic bounce light
    let bounceGrad = makeGradient([
        (0.0, srgb(0xFFA6A0, 0.36)),
        (0.55, srgb(0xE8605B, 0.08)),
        (1.0, srgb(0x000000, 0.0)),
    ])
    ctx.drawRadialGradient(
        bounceGrad,
        startCenter: CGPoint(x: dropCenter.x + 10.0, y: dropCenter.y - 92.0),
        startRadius: 0.0,
        endCenter: CGPoint(x: dropCenter.x + 6.0, y: dropCenter.y - 78.0),
        endRadius: 68.0,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Silky blurred specular gleam along upper-left curve (rendered via glowing shadow, not flat pill)
    ctx.saveGState()
    let gleam = CGMutablePath()
    gleam.move(to: CGPoint(x: dropCenter.x - 18.0, y: dropCenter.y + 56.0))
    gleam.addCurve(
        to: CGPoint(x: dropCenter.x - 48.0, y: dropCenter.y - 38.0),
        control1: CGPoint(x: dropCenter.x - 42.0, y: dropCenter.y + 20.0),
        control2: CGPoint(x: dropCenter.x - 56.0, y: dropCenter.y - 8.0)
    )
    ctx.setShadow(offset: .zero, blur: 10.0, color: srgb(0xFFF0EE, 0.65))
    ctx.addPath(gleam)
    ctx.setStrokeColor(srgb(0xFFF4F2, 0.44))
    ctx.setLineWidth(7.5)
    ctx.setLineCap(.round)
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState() // End droplet clip

    // Crisp micro specular rim around droplet silhouette
    ctx.saveGState()
    ctx.addPath(dropPath)
    ctx.setStrokeColor(srgb(0xFFB5B0, 0.25))
    ctx.setLineWidth(1.8)
    ctx.strokePath()
    ctx.restoreGState()

    // 6. Top-Lit Anodized Inner Edge Bevel Highlight (inside tile clip)
    let innerEdgeRect = tileRect.insetBy(dx: 1.5, dy: 1.5)
    let innerEdgePath = makeAppleSquirclePath(rect: innerEdgeRect)
    let innerEdgeStroked = innerEdgePath.copy(
        strokingWithWidth: 3.2,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 10.0
    )
    ctx.saveGState()
    ctx.addPath(innerEdgeStroked)
    ctx.clip()
    let bevelGrad = makeGradient([
        (0.0, srgb(0xFFFFFF, 0.28)),
        (0.18, srgb(0xFFFFFF, 0.11)),
        (0.65, srgb(0xFFFFFF, 0.03)),
        (1.0, srgb(0xFFFFFF, 0.07)),
    ])
    ctx.drawLinearGradient(
        bevelGrad,
        start: CGPoint(x: 512.0, y: tileRect.maxY),
        end: CGPoint(x: 512.0, y: tileRect.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    ctx.restoreGState() // End tile clip

    // Crisp hairline outer contour so light wallpapers never wash out the squircle edge
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.setStrokeColor(srgb(0x090C10, 0.42))
    ctx.setLineWidth(1.5)
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

// MARK: - PNG & ICNS Export

func resizeImage(_ src: CGImage, to px: Int) -> CGImage {
    let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: px * 4,
        space: srgbSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    ctx.draw(src, in: CGRect(x: 0, y: 0, width: px, height: px))
    return ctx.makeImage()!
}

func writePNG(_ img: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: img)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "generate_icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    try data.write(to: url)
}

func renderPreviewSheet(_ master: CGImage, to url: URL) throws {
    let w = 1280
    let h = 760
    let ctx = CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: srgbSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high

    // Top half: macOS Light canvas (#F4F7FB)
    ctx.setFillColor(srgb(0xF4F7FB, 1.0))
    ctx.fill(CGRect(x: 0, y: h / 2, width: w, height: h / 2))

    // Bottom half: macOS Dark canvas (#15191E)
    ctx.setFillColor(srgb(0x15191E, 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h / 2))

    // Simulated Light Dock bar
    let lightDock = CGPath(roundedRect: CGRect(x: 560, y: h / 2 + 76, width: 640, height: 112), cornerWidth: 28, cornerHeight: 28, transform: nil)
    ctx.setFillColor(srgb(0xFFFFFF, 0.72))
    ctx.addPath(lightDock)
    ctx.fillPath()
    ctx.setStrokeColor(srgb(0x1E2227, 0.10))
    ctx.setLineWidth(1.5)
    ctx.addPath(lightDock)
    ctx.strokePath()

    // Simulated Dark Dock bar
    let darkDock = CGPath(roundedRect: CGRect(x: 560, y: 76, width: 640, height: 112), cornerWidth: 28, cornerHeight: 28, transform: nil)
    ctx.setFillColor(srgb(0x28303B, 0.68))
    ctx.addPath(darkDock)
    ctx.fillPath()
    ctx.setStrokeColor(srgb(0xFFFFFF, 0.12))
    ctx.setLineWidth(1.5)
    ctx.addPath(darkDock)
    ctx.strokePath()

    // Draw hero 280px icon on both Light and Dark panels
    ctx.draw(master, in: CGRect(x: 110, y: h / 2 + 50, width: 280, height: 280))
    ctx.draw(master, in: CGRect(x: 110, y: 50, width: 280, height: 280))

    // Draw size ramp (96, 64, 48, 32, 16) inside both Light and Dark Docks
    let sizes: [(CGFloat, CGFloat)] = [(96, 610), (64, 754), (48, 864), (32, 956), (16, 1028)]
    for (sz, x) in sizes {
        let resized = resizeImage(master, to: max(16, Int(sz * 2)))
        ctx.draw(resized, in: CGRect(x: x, y: CGFloat(h / 2) + 76.0 + (112.0 - sz) * 0.5, width: sz, height: sz))
        ctx.draw(resized, in: CGRect(x: x, y: 76.0 + (112.0 - sz) * 0.5, width: sz, height: sz))
    }

    try writePNG(ctx.makeImage()!, to: url)
}

// MARK: - Main Execution

let master = renderMasterIcon(size: 1024)

let fm = FileManager.default
let outURL = URL(fileURLWithPath: outIcnsPath)
try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

let tmpDir = fm.temporaryDirectory.appendingPathComponent("blood-clean-icon-\(UUID().uuidString)")
let iconsetDir = tmpDir.appendingPathComponent("AppIcon.iconset")
try fm.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmpDir) }

let iconSlots: [(String, Int)] = [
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

for (filename, px) in iconSlots {
    let img = (px == 1024) ? master : resizeImage(master, to: px)
    try writePNG(img, to: iconsetDir.appendingPathComponent(filename))
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetDir.path, "-o", outURL.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("error: iconutil exited with status \(proc.terminationStatus)\n", stderr)
    exit(1)
}

if let pPath = previewPath {
    let pURL = URL(fileURLWithPath: pPath)
    try fm.createDirectory(at: pURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try renderPreviewSheet(master, to: pURL)
}

print("Generated \(outURL.path)")
