import CoreGraphics
import CryptoKit
import Foundation
import Vision
import WeChatForAgentCore
import WeChatVaultCore

/// Geometry & visible-row recognizer for macOS WeChat 4.x's left session list sidebar.
/// Combines avatar-column visual band detection (so even pure-emoji contact titles with empty OCR
/// are still discovered and clicked) with Apple Vision OCR for titles, timestamps, and previews.
public final class WeChatSidebarRecognizer: Sendable {
    public struct SidebarGeometry: Equatable, Sendable {
        public let hasSidebar: Bool
        /// Normalized `[0...1]` X bounds inside the full WeChat window.
        public let sidebarLeft: Double
        public let sidebarRight: Double
        /// Normalized `[0...1]` Y bounds (Quartz top-left origin) of the scrollable chat list below the search bar.
        public let sidebarTop: Double
        public let sidebarBottom: Double
        public let logicalWidth: Double
        public let logicalHeight: Double

        public init(
            hasSidebar: Bool,
            sidebarLeft: Double,
            sidebarRight: Double,
            sidebarTop: Double,
            sidebarBottom: Double,
            logicalWidth: Double,
            logicalHeight: Double
        ) {
            self.hasSidebar = hasSidebar
            self.sidebarLeft = sidebarLeft
            self.sidebarRight = sidebarRight
            self.sidebarTop = sidebarTop
            self.sidebarBottom = sidebarBottom
            self.logicalWidth = logicalWidth
            self.logicalHeight = logicalHeight
        }

        public var sidebarWidthRatio: Double {
            max(0.0, sidebarRight - sidebarLeft)
        }

        public var sidebarHeightRatio: Double {
            max(0.0, sidebarBottom - sidebarTop)
        }

        public func scrollCenterPoint(in windowFrame: CGRect) -> CGPoint {
            let cx = windowFrame.minX + windowFrame.width * (sidebarLeft + sidebarWidthRatio * 0.52)
            let cy = windowFrame.minY + windowFrame.height * (sidebarTop + sidebarHeightRatio * 0.50)
            return CGPoint(x: cx, y: cy)
        }

        /// Scroll ~65% of visible sidebar list height per page so rows overlap safely without skips.
        public var pageScrollPixels: Int32 {
            let visibleH = logicalHeight * sidebarHeightRatio
            return Int32(max(180.0, min(580.0, visibleH * 0.65)))
        }
    }

    public struct RecognizedSidebarSnapshot: Equatable, Sendable {
        public let geometry: SidebarGeometry
        public let sidebarHash: String
        public let rows: [DiscoveredSidebarRow]
    }

    private struct AvatarBand {
        let topPx: Int
        let botPx: Int
        let dHash: UInt64

        var midPx: Int { (topPx + botPx) / 2 }
    }

    private struct TextObs {
        let text: String
        /// Normalized `[0...1]` X inside the text column (`0` = left edge next to avatar, `1` = right edge).
        let localX: Double
        let localMaxX: Double
        /// Pixel Y (top-down) inside the sidebar list crop.
        let midYPx: Int
        let topYPx: Int
    }

    private static let sidebarTimePattern =
        #"^(?:昨天|前天|Yesterday|Today|星期[一二三四五六日天]|周[一二三四五六日天]|(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun)(?:day)?|\d{2,4}[/-]\d{1,2}[/-]\d{1,2}|\d{1,2}[/-]\d{1,2}|\d{4}年\d{1,2}月\d{1,2}日|\d{1,2}月\d{1,2}日|(?:上午|下午|晚上|凌晨|中午)?\s*\d{1,2}:\d{2})$"#

    public init() {}

    // MARK: - Sidebar Geometry & Fast Hash

    public func detectSidebarGeometry(
        cgImage: CGImage,
        paneLeft: Double,
        headerBottom: Double,
        windowFrameWidth: Double,
        windowFrameHeight: Double
    ) -> SidebarGeometry {
        let logicalW = windowFrameWidth > 100
            ? windowFrameWidth
            : (cgImage.width >= 1500 ? Double(cgImage.width) / 2.0 : Double(cgImage.width))
        let logicalH = windowFrameHeight > 100
            ? windowFrameHeight
            : (cgImage.height >= 1200 ? Double(cgImage.height) / 2.0 : Double(cgImage.height))

        guard paneLeft >= 0.12 else {
            return SidebarGeometry(
                hasSidebar: false,
                sidebarLeft: 0,
                sidebarRight: 0,
                sidebarTop: 0,
                sidebarBottom: 0,
                logicalWidth: logicalW,
                logicalHeight: logicalH
            )
        }

        let sidebarRight = max(0.10, paneLeft - 0.002)
        let sidebarLeft = detectNavRailBoundary(
            cgImage: cgImage,
            sidebarRight: sidebarRight,
            logicalWidth: logicalW
        )
        let minTop = min(0.18, 54.0 / max(200.0, logicalH))
        let sidebarTop = max(minTop, min(0.22, headerBottom + 0.004))
        let sidebarBottom = 0.985

        let hasValidWidth = (sidebarRight - sidebarLeft) * logicalW >= 120.0
        return SidebarGeometry(
            hasSidebar: hasValidWidth,
            sidebarLeft: sidebarLeft,
            sidebarRight: sidebarRight,
            sidebarTop: sidebarTop,
            sidebarBottom: sidebarBottom,
            logicalWidth: logicalW,
            logicalHeight: logicalH
        )
    }

    /// Detects the vertical border separating WeChat's leftmost icon navigation rail (~52-68pt)
    /// from the scrollable session list column.
    private func detectNavRailBoundary(
        cgImage: CGImage,
        sidebarRight: Double,
        logicalWidth: Double
    ) -> Double {
        let fallback = min(max(0.03, 62.0 / max(320.0, logicalWidth)), sidebarRight * 0.30)
        guard cgImage.width >= 400, cgImage.height >= 300 else { return fallback }

        let sampleW = 480
        let sampleH = 120
        var gray = [UInt8](repeating: 0, count: sampleW * sampleH)
        guard let ctx = CGContext(
            data: &gray,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return fallback }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        let minRatio = max(0.025, 42.0 / max(320.0, logicalWidth))
        let maxRatio = min(sidebarRight * 0.42, 92.0 / max(320.0, logicalWidth))
        guard minRatio < maxRatio else { return fallback }

        let xMin = max(2, Int(Double(sampleW) * minRatio))
        let xMax = min(sampleW - 4, Int(Double(sampleW) * maxRatio))
        let yStart = Int(Double(sampleH) * 0.16)
        let yEnd = Int(Double(sampleH) * 0.84)
        let rows = max(1, yEnd - yStart)

        var bestX = -1
        var bestScore = 0.0
        for x in xMin...xMax {
            var localHits = 0
            var diffSum = 0.0
            for y in yStart..<yEnd {
                let c = Int(gray[y * sampleW + x])
                let prev = Int(gray[y * sampleW + max(0, x - 1)])
                let l2 = Int(gray[y * sampleW + max(0, x - 2)])
                let r2 = Int(gray[y * sampleW + min(sampleW - 1, x + 2)])
                let localDiff = abs(c - prev)
                let spanDiff = abs(r2 - l2)
                if localDiff >= 4 && spanDiff >= 6 {
                    localHits += 1
                    diffSum += Double(localDiff + spanDiff)
                }
            }
            let ratio = Double(localHits) / Double(rows)
            guard ratio >= 0.70 else { continue }
            let score = ratio * 100.0 + (diffSum / Double(rows)) * 0.25
            if score > bestScore {
                bestScore = score
                bestX = x
            }
        }
        guard bestX > 0 else { return fallback }
        return min(maxRatio, max(minRatio, Double(bestX) / Double(sampleW) + 0.002))
    }

    /// Computes a scrollbar-insensitive perceptual hash of the sidebar list crop for fast top/bottom detection.
    public func computeSidebarHash(cgImage: CGImage, geometry: SidebarGeometry) -> String {
        guard geometry.hasSidebar else { return "" }
        // Trim 1.8% from right edge so overlay scrollbar fade-in/out never produces false motion.
        let cropX = max(0, Int((geometry.sidebarLeft + 0.005) * Double(cgImage.width)))
        let cropRight = min(cgImage.width, Int(max(geometry.sidebarLeft + 0.05, geometry.sidebarRight - 0.018) * Double(cgImage.width)))
        let cropY = max(0, Int((geometry.sidebarTop + 0.005) * Double(cgImage.height)))
        let cropBottom = min(cgImage.height, Int((geometry.sidebarBottom - 0.005) * Double(cgImage.height)))
        let cropW = cropRight - cropX
        let cropH = cropBottom - cropY
        guard cropW >= 24, cropH >= 48,
              let cropped = cgImage.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH))
        else { return "" }

        let sw = 40
        let sh = 80
        var gray = [UInt8](repeating: 0, count: sw * sh)
        guard let ctx = CGContext(
            data: &gray,
            width: sw,
            height: sh,
            bitsPerComponent: 8,
            bytesPerRow: sw,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return "" }
        ctx.interpolationQuality = .low
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: sw, height: sh))

        // Quantize to 16-level buckets to suppress subtle anti-aliasing/hover shimmer.
        for i in gray.indices {
            gray[i] = gray[i] >> 4
        }
        let digest = SHA256.hash(data: Data(gray))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Full Sidebar Row Recognition

    /// Recognizes all cleanly clickable chat rows currently visible in WeChat's left session list.
    public func recognizeSidebar(
        cgImage: CGImage,
        paneLeft: Double,
        headerBottom: Double,
        windowFrameWidth: Double,
        windowFrameHeight: Double
    ) throws -> RecognizedSidebarSnapshot {
        let geometry = detectSidebarGeometry(
            cgImage: cgImage,
            paneLeft: paneLeft,
            headerBottom: headerBottom,
            windowFrameWidth: windowFrameWidth,
            windowFrameHeight: windowFrameHeight
        )
        let hash = computeSidebarHash(cgImage: cgImage, geometry: geometry)
        guard geometry.hasSidebar else {
            return RecognizedSidebarSnapshot(geometry: geometry, sidebarHash: hash, rows: [])
        }

        let fullW = Double(cgImage.width)
        let fullH = Double(cgImage.height)
        let displayScale = max(1.0, fullW / max(1.0, geometry.logicalWidth))

        let cropX = max(0, Int((geometry.sidebarLeft * fullW).rounded(.down)))
        let cropR = min(cgImage.width, Int((geometry.sidebarRight * fullW).rounded(.up)))
        let cropY = max(0, Int((geometry.sidebarTop * fullH).rounded(.down)))
        let cropB = min(cgImage.height, Int((geometry.sidebarBottom * fullH).rounded(.up)))
        let cropW = cropR - cropX
        let cropH = cropB - cropY
        guard cropW >= 80, cropH >= 80,
              let listImage = cgImage.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH))
        else {
            return RecognizedSidebarSnapshot(geometry: geometry, sidebarHash: hash, rows: [])
        }

        // Step 1: Detect avatar slots along the left edge of the session list.
        let avatarBands = detectAvatarBands(in: listImage, displayScale: displayScale)

        // Step 2: OCR the text column to the right of the avatar column (`>= 54pt` from sidebarLeft).
        let avatarColPx = min(cropW / 2, Int((54.0 * displayScale).rounded()))
        let textCropW = max(24, cropW - avatarColPx - Int((4.0 * displayScale).rounded()))
        let textObs: [TextObs]
        if let textImage = listImage.cropping(to: CGRect(x: avatarColPx, y: 0, width: textCropW, height: cropH)) {
            textObs = try recognizeSidebarText(in: textImage, listHeightPx: cropH)
        } else {
            textObs = []
        }

        // Step 3: Cluster text observations into rows (avatar-anchored when available; Y-clustered fallback otherwise).
        let rows = buildDiscoveredRows(
            avatarBands: avatarBands,
            textObs: textObs,
            listHeightPx: cropH,
            displayScale: displayScale,
            geometry: geometry
        )

        return RecognizedSidebarSnapshot(
            geometry: geometry,
            sidebarHash: hash,
            rows: rows
        )
    }

    // MARK: - Avatar Band Detection & Row Assembly

    private func detectAvatarBands(in listImage: CGImage, displayScale: Double) -> [AvatarBand] {
        let w = listImage.width
        let h = listImage.height
        guard w > 40, h > 40 else { return [] }

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: info
        ) else { return [] }
        ctx.draw(listImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Estimate sidebar background luminance from both left gutter (2..8pt) and right interior margin
        // (excluding the rightmost overlay scrollbar) so a slight nav-rail offset never skews `bgLuma`.
        let gutterMin = max(0, Int((2.0 * displayScale).rounded()))
        let gutterMax = max(gutterMin + 1, min(w - 1, Int((8.0 * displayScale).rounded())))
        let rightMarginLo = max(gutterMax, w - Int((22.0 * displayScale).rounded()))
        let rightMarginHi = max(rightMarginLo + 1, w - Int((12.0 * displayScale).rounded()))
        var bins = [Int](repeating: 0, count: 256)
        for y in stride(from: 0, to: h, by: max(1, Int(displayScale.rounded()))) {
            let rowBase = y * w
            for x in gutterMin..<gutterMax {
                let i = (rowBase + x) * 4
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                if max(r, max(g, b)) - min(r, min(g, b)) <= 12 {
                    bins[(r + g + b) / 3] += 1
                }
            }
            for x in rightMarginLo..<rightMarginHi where x < w {
                let i = (rowBase + x) * 4
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                if max(r, max(g, b)) - min(r, min(g, b)) <= 12 {
                    bins[(r + g + b) / 3] += 1
                }
            }
        }
        var bgLuma = 247
        var bgMax = 0
        for v in 0..<256 where bins[v] > bgMax {
            bgMax = bins[v]
            bgLuma = v
        }

        let avL = max(0, Int((10.0 * displayScale).rounded()))
        let avR = min(w - 1, Int((52.0 * displayScale).rounded()))
        guard avR > avL + 10 else { return [] }
        let avSpan = max(1, avR - avL)

        // Compute per-row foreground pixel coverage in the avatar strip.
        var isForegroundRow = [Bool](repeating: false, count: h)
        for y in 0..<h {
            let rowBase = y * w
            var fg = 0
            for x in avL..<avR {
                let i = (rowBase + x) * 4
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                let luma = (r + g + b) / 3
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                if abs(luma - bgLuma) >= 14 || chroma >= 16 {
                    fg += 1
                }
            }
            isForegroundRow[y] = (fg * 100) >= (avSpan * 36)
        }

        // Merge tiny 1-2pt gaps inside an avatar (e.g. a bright white stripe across an avatar photo).
        let bridgeGap = max(2, Int((3.0 * displayScale).rounded()))
        var bands: [(Int, Int)] = []
        var y = 0
        while y < h {
            if isForegroundRow[y] {
                let start = y
                var end = y
                var gap = 0
                y += 1
                while y < h {
                    if isForegroundRow[y] {
                        end = y
                        gap = 0
                    } else {
                        gap += 1
                        if gap > bridgeGap { break }
                    }
                    y += 1
                }
                let bandH = end - start + 1
                let minH = Int((26.0 * displayScale).rounded())
                let maxH = Int((56.0 * displayScale).rounded())
                if bandH >= minH && bandH <= maxH {
                    bands.append((start, end))
                }
            } else {
                y += 1
            }
        }

        return bands.map { (topPx, botPx) in
            let hash = computeAvatarDHash(rgba: rgba, width: w, height: h, x0: avL, x1: avR, y0: topPx, y1: botPx)
            return AvatarBand(topPx: topPx, botPx: botPx, dHash: hash)
        }
    }

    /// Computes a 64-bit avatar fingerprint combining a 48-bit (8x6) spatial dHash with a 16-bit
    /// average RGB565 color signature so even clean geometric or solid-color avatars stay distinct
    /// and deterministic across overlapping sidebar scroll pages.
    private func computeAvatarDHash(
        rgba: [UInt8],
        width: Int,
        height: Int,
        x0: Int,
        x1: Int,
        y0: Int,
        y1: Int
    ) -> UInt64 {
        let bw = max(1, x1 - x0)
        let bh = max(1, y1 - y0)
        var grid = [Int](repeating: 0, count: 9 * 6)
        var rSum = 0
        var gSum = 0
        var bSum = 0
        var count = 0

        for gy in 0..<6 {
            let py = min(height - 1, max(0, y0 + (bh * (gy * 2 + 1)) / 12))
            let rowBase = py * width
            for gx in 0..<9 {
                let px = min(width - 1, max(0, x0 + (bw * (gx * 2 + 1)) / 18))
                let idx = (rowBase + px) * 4
                let r = Int(rgba[idx]), g = Int(rgba[idx + 1]), b = Int(rgba[idx + 2])
                grid[gy * 9 + gx] = (r * 30 + g * 59 + b * 11) / 100
                rSum += r
                gSum += g
                bSum += b
                count += 1
            }
        }
        var hash: UInt64 = 0
        var bit: UInt64 = 1
        for gy in 0..<6 {
            for gx in 0..<8 {
                if grid[gy * 9 + gx] < grid[gy * 9 + gx + 1] {
                    hash |= bit
                }
                bit &<<= 1
            }
        }
        let safeCount = max(1, count)
        let r5 = UInt64((rSum / safeCount) >> 3) & 0x1F
        let g6 = UInt64((gSum / safeCount) >> 2) & 0x3F
        let b5 = UInt64((bSum / safeCount) >> 3) & 0x1F
        let rgb565 = (r5 << 11) | (g6 << 5) | b5
        hash |= (rgb565 << 48)
        return hash
    }

    private func recognizeSidebarText(in textImage: CGImage, listHeightPx: Int) throws -> [TextObs] {
        var collected: [TextObs] = []
        let request = VNRecognizeTextRequest { req, _ in
            guard let results = req.results as? [VNRecognizedTextObservation] else { return }
            for obs in results {
                guard let top = obs.topCandidates(1).first, top.confidence >= 0.30 else { continue }
                let raw = TextSanitizer.singleLine(top.string)
                guard !raw.isEmpty else { continue }
                let bb = obs.boundingBox
                let midY = Int(((1.0 - bb.midY) * Double(listHeightPx)).rounded())
                let topY = Int(((1.0 - bb.maxY) * Double(listHeightPx)).rounded())
                collected.append(TextObs(
                    text: raw,
                    localX: Double(bb.minX),
                    localMaxX: Double(bb.maxX),
                    midYPx: midY,
                    topYPx: topY
                ))
            }
        }
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: textImage, options: [:]).perform([request])
        return collected
    }

    private func buildDiscoveredRows(
        avatarBands: [AvatarBand],
        textObs: [TextObs],
        listHeightPx: Int,
        displayScale: Double,
        geometry: SidebarGeometry
    ) -> [DiscoveredSidebarRow] {
        let safeMarginPx = Int((14.0 * displayScale).rounded())
        let rowHalfSpanPx = Int((31.0 * displayScale).rounded())
        let clickX = geometry.sidebarLeft + geometry.sidebarWidthRatio * 0.55

        struct RowCluster {
            let centerYPx: Int
            let avatarHash: UInt64?
            var items: [TextObs]
        }

        var clusters: [RowCluster] = []

        if !avatarBands.isEmpty {
            clusters = avatarBands.map { RowCluster(centerYPx: $0.midPx, avatarHash: $0.dHash, items: []) }
            for obs in textObs {
                var bestIdx: Int? = nil
                var bestDist = Int.max
                for (i, c) in clusters.enumerated() {
                    let d = abs(obs.midYPx - c.centerYPx)
                    if d <= rowHalfSpanPx && d < bestDist {
                        bestDist = d
                        bestIdx = i
                    }
                }
                if let bestIdx {
                    clusters[bestIdx].items.append(obs)
                }
            }
        } else {
            // Fallback: cluster text observations by vertical spacing when no avatars were detected.
            let sorted = textObs.sorted { $0.midYPx < $1.midYPx }
            let splitGapPx = Int((34.0 * displayScale).rounded())
            for obs in sorted {
                if let last = clusters.last, abs(obs.midYPx - last.centerYPx) <= splitGapPx {
                    clusters[clusters.count - 1].items.append(obs)
                } else {
                    clusters.append(RowCluster(centerYPx: obs.midYPx, avatarHash: nil, items: [obs]))
                }
            }
        }

        var out: [DiscoveredSidebarRow] = []
        for cluster in clusters {
            guard cluster.centerYPx >= safeMarginPx,
                  cluster.centerYPx <= listHeightPx - safeMarginPx
            else { continue }

            let sortedItems = cluster.items.sorted { a, b in
                if abs(a.midYPx - b.midYPx) > Int((8.0 * displayScale).rounded()) {
                    return a.midYPx < b.midYPx
                }
                return a.localX < b.localX
            }

            let splitThresholdPx = cluster.centerYPx + Int((2.0 * displayScale).rounded())
            var titleParts: [TextObs] = []
            var timeLabel: String? = nil
            var previewParts: [TextObs] = []

            for item in sortedItems {
                if item.midYPx <= splitThresholdPx {
                    if item.localMaxX >= 0.72,
                       item.text.range(of: Self.sidebarTimePattern, options: .regularExpression) != nil
                    {
                        timeLabel = item.text
                    } else {
                        titleParts.append(item)
                    }
                } else {
                    previewParts.append(item)
                }
            }

            // If all text landed slightly below midY (e.g. single-line row without preview), promote first line to title.
            if titleParts.isEmpty && !previewParts.isEmpty {
                let firstY = previewParts[0].midYPx
                let lineTol = Int((8.0 * displayScale).rounded())
                let promoted = previewParts.filter { abs($0.midYPx - firstY) <= lineTol }
                let remaining = previewParts.filter { abs($0.midYPx - firstY) > lineTol }
                for item in promoted {
                    if item.localMaxX >= 0.72,
                       item.text.range(of: Self.sidebarTimePattern, options: .regularExpression) != nil
                    {
                        timeLabel = item.text
                    } else {
                        titleParts.append(item)
                    }
                }
                previewParts = remaining
            }

            let rawTitle = titleParts
                .sorted { $0.localX < $1.localX }
                .map(\.text)
                .joined(separator: " ")
            let cleanedTitle = TextSanitizer.stripIconArtifacts(
                TextSanitizer.sanitize(rawTitle, as: .ocrTitle)
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = previewParts
                .sorted { $0.localX < $1.localX }
                .map(\.text)
                .joined(separator: " ")

            // Pure-emoji contact: avatar present, OCR title empty -> still emit with avatar hash!
            let isPureEmoji = cleanedTitle.isEmpty
            if isPureEmoji && cluster.avatarHash == nil {
                continue
            }

            let displayTitle = isPureEmoji ? "纯表情/符号会话" : cleanedTitle
            let kind = isPureEmoji ? .chat : SidebarSessionClassifier.classify(rawTitle: cleanedTitle)
            let sessionKey = SidebarSessionClassifier.stableSessionKey(
                title: isPureEmoji ? "" : cleanedTitle,
                avatarHash: cluster.avatarHash
            )
            let normCenterY = geometry.sidebarTop
                + (Double(cluster.centerYPx) / Double(max(1, listHeightPx))) * geometry.sidebarHeightRatio

            out.append(DiscoveredSidebarRow(
                id: sessionKey,
                title: displayTitle,
                sessionKey: sessionKey,
                lastTimeLabel: timeLabel,
                previewSnippet: preview.isEmpty ? nil : preview,
                kind: kind,
                avatarHash: cluster.avatarHash,
                isPureEmojiOrUntexted: isPureEmoji,
                normalizedCenterX: clickX,
                normalizedCenterY: normCenterY
            ))
        }

        return out
    }
}
