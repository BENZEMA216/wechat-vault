#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output-png-path>\n", stderr)
    exit(2)
}

let outputPath = CommandLine.arguments[1]
let size = 1024
let rect = CGRect(x: 0, y: 0, width: size, height: size)

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: size,
    pixelsHigh: size,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fputs("Failed to allocate bitmap\n", stderr)
    exit(1)
}

NSGraphicsContext.saveGraphicsState()
guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
NSGraphicsContext.current = ctx
let cg = ctx.cgContext

// Outer macOS icon canvas margin
let inset: CGFloat = 92
let cardRect = rect.insetBy(dx: inset, dy: inset)
let cornerRadius: CGFloat = 192
let bgPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

// Deep emerald-slate vertical gradient background
cg.saveGState()
cg.addPath(bgPath)
cg.clip()
let cs = CGColorSpaceCreateDeviceRGB()
let bgColors = [
    CGColor(colorSpace: cs, components: [0.06, 0.36, 0.21, 1.0])!,
    CGColor(colorSpace: cs, components: [0.04, 0.22, 0.16, 1.0])!,
] as CFArray
if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0]) {
    cg.drawLinearGradient(
        grad,
        start: CGPoint(x: cardRect.midX, y: cardRect.maxY),
        end: CGPoint(x: cardRect.midX, y: cardRect.minY),
        options: []
    )
}

// Subtle top highlight glow
let glowColors = [
    CGColor(colorSpace: cs, components: [0.35, 0.92, 0.58, 0.24])!,
    CGColor(colorSpace: cs, components: [0.35, 0.92, 0.58, 0.0])!,
] as CFArray
if let glow = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0]) {
    cg.drawRadialGradient(
        glow,
        startCenter: CGPoint(x: cardRect.midX, y: cardRect.maxY - 90),
        startRadius: 0,
        endCenter: CGPoint(x: cardRect.midX, y: cardRect.maxY - 90),
        endRadius: 520,
        options: []
    )
}
cg.restoreGState()

// Subtle inner rim
cg.saveGState()
cg.addPath(bgPath)
cg.setStrokeColor(CGColor(colorSpace: cs, components: [0.55, 0.95, 0.72, 0.28])!)
cg.setLineWidth(6)
cg.strokePath()
cg.restoreGState()

// Vault box body (crisp off-white layered archive drawer)
let boxW: CGFloat = 520
let boxH: CGFloat = 390
let boxX = (CGFloat(size) - boxW) / 2
let boxY: CGFloat = 260
let boxRect = CGRect(x: boxX, y: boxY, width: boxW, height: boxH)

// Back archive sheet (gives subtle multi-chat stack depth)
let backSheet = CGRect(x: boxX + 38, y: boxY + boxH - 36, width: boxW - 76, height: 118)
let backPath = CGPath(roundedRect: backSheet, cornerWidth: 42, cornerHeight: 42, transform: nil)
cg.setFillColor(CGColor(colorSpace: cs, components: [0.68, 0.96, 0.79, 0.55])!)
cg.addPath(backPath)
cg.fillPath()

// Middle archive sheet
let midSheet = CGRect(x: boxX + 20, y: boxY + boxH - 64, width: boxW - 40, height: 114)
let midPath = CGPath(roundedRect: midSheet, cornerWidth: 44, cornerHeight: 44, transform: nil)
cg.setFillColor(CGColor(colorSpace: cs, components: [0.85, 0.99, 0.90, 0.80])!)
cg.addPath(midPath)
cg.fillPath()

// Front vault body
let frontPath = CGPath(roundedRect: boxRect, cornerWidth: 68, cornerHeight: 68, transform: nil)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -18), blur: 34, color: CGColor(colorSpace: cs, components: [0, 0, 0, 0.32])!)
cg.setFillColor(CGColor(colorSpace: cs, components: [0.97, 0.99, 0.98, 1.0])!)
cg.addPath(frontPath)
cg.fillPath()
cg.restoreGState()

// Emerald chat-vault emblem centered on front vault face
let badgeCenter = CGPoint(x: boxRect.midX, y: boxRect.midY + 6)
let bubbleR: CGFloat = 94
cg.setFillColor(CGColor(colorSpace: cs, components: [0.08, 0.52, 0.25, 1.0])!)
cg.fillEllipse(in: CGRect(
    x: badgeCenter.x - bubbleR,
    y: badgeCenter.y - bubbleR,
    width: bubbleR * 2,
    height: bubbleR * 2
))

// Crisp white downward archive arrow inside emerald circle
cg.saveGState()
cg.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 1.0])!)
cg.setLineWidth(24)
cg.setLineCap(.round)
cg.setLineJoin(.round)
// Vertical shaft
cg.move(to: CGPoint(x: badgeCenter.x, y: badgeCenter.y + 42))
cg.addLine(to: CGPoint(x: badgeCenter.x, y: badgeCenter.y - 26))
// Chevron head
cg.move(to: CGPoint(x: badgeCenter.x - 34, y: badgeCenter.y - 2))
cg.addLine(to: CGPoint(x: badgeCenter.x, y: badgeCenter.y - 36))
cg.addLine(to: CGPoint(x: badgeCenter.x + 34, y: badgeCenter.y - 2))
// Vault tray bar
cg.move(to: CGPoint(x: badgeCenter.x - 42, y: badgeCenter.y - 52))
cg.addLine(to: CGPoint(x: badgeCenter.x + 42, y: badgeCenter.y - 52))
cg.strokePath()
cg.restoreGState()

NSGraphicsContext.restoreGraphicsState()

guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}
let outURL = URL(fileURLWithPath: outputPath)
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try pngData.write(to: outURL)
print("Generated icon: \(outputPath)")
