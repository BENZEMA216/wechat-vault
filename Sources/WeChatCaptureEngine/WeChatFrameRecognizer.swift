import CoreGraphics
import CryptoKit
import Foundation
import ScreenCaptureKit
import Vision
import WeChatForAgentCore

public struct RecognizedChatFrame: Sendable {
    public let title: String
    public let isGroup: Bool
    public let bubbles: [CapturedBubble]
    public let paneLeft: Double
    public let paneRight: Double
    public let inputFloor: Double
    public let frameHash: String
    public let usedFallbackTitle: Bool
    public let skippedMediaCount: Int
    public let newlyCreatedMediaPaths: Set<String>

    public init(
        title: String,
        isGroup: Bool,
        bubbles: [CapturedBubble],
        paneLeft: Double,
        paneRight: Double = 1.0,
        inputFloor: Double,
        frameHash: String,
        usedFallbackTitle: Bool = false,
        skippedMediaCount: Int = 0,
        newlyCreatedMediaPaths: Set<String> = []
    ) {
        self.title = title
        self.isGroup = isGroup
        self.bubbles = bubbles
        self.paneLeft = paneLeft
        self.paneRight = paneRight
        self.inputFloor = inputFloor
        self.frameHash = frameHash
        self.usedFallbackTitle = usedFallbackTitle
        self.skippedMediaCount = skippedMediaCount
        self.newlyCreatedMediaPaths = newlyCreatedMediaPaths
    }
}

/// Pure in-memory Apple Vision + ScreenCaptureKit recognizer for macOS WeChat 4.x chat windows.
/// Preserves green/white bubble side detection, group sender labels, centered time dividers,
/// and viewport edge clipping metadata for `TimelineStitcher`. Zero screenshots ever touch disk.
public final class WeChatFrameRecognizer: Sendable {
    private static let chromeExact: Set<String> = [
        "微信", "WeChat", "搜索", "Search", "聊天", "通讯录", "收藏", "朋友圈", "视频号",
        "看一看", "搜一搜", "小程序", "发送", "Send", "表情", "发送文件", "截图", "聊天记录",
        "语音通话", "视频通话", "置顶", "更多", "折叠置顶聊天", "以下为新消息", "查看更多消息", "...", "···",
    ]
    private static let timeDividerPattern = #"^(?:(?:昨天|今天|前天|星期[一二三四五六日天]|周[一二三四五六日天]|\d{4}年\d{1,2}月\d{1,2}日|\d{1,2}月\d{1,2}日)\s*|(?:(?:\d{4}[/-])?\d{1,2}[/-]\d{1,2})\s+)?(?:上午|下午|晚上|凌晨|中午)?\s*\d{1,2}:\d{2}$"#
    private static let cardFooterPlatformBadges: Set<String> = [
        "小红书", "微信公众号", "微信公众平台", "哔哩哔哩", "知乎", "抖音", "微博", "小程序",
    ]
    private static let urlDelimiterSuffixes: Set<Character> = ["-", "/", "_", "=", "?", "&", ".", "%"]
    private static let urlPathQuerySeparators: Set<Character> = ["/", "?", "&", "=", "#", "_", "%"]
    private static let cjkNoJoinTrailing: Set<Character> = [
        "。", "！", "？", "!", "?", "：", ":", "；", ";", "）", ")",
    ]
    private static let cjkJoinLeadingPunctuation: Set<Character> = [
        "，", "。", "、", "？", "！", "）", "」", "”",
    ]

    public enum SurfaceKind: Equatable, Sendable {
        case greenBubble
        case peerBubble
        case canvas
        case nonBubble
        /// Used when no RGBA buffer was provided (e.g., synthetic unit tests calling `buildBubbles` directly).
        case unknown
    }

    private static let explicitNonChatHeaders: Set<String> = [
        "微信", "wechat", "搜索", "search", "聊天", "通讯录", "收藏", "朋友圈", "视频号",
        "看一看", "搜一搜", "小程序", "图片查看", "图片与视频", "文件预览", "设置", "偏好设置",
        "更多", "置顶", "折叠置顶聊天", "聊天记录", "订阅号消息", "服务通知", "微信团队",
        "腾讯新闻", "微信运动", "微信支付", "wechat pay", "公众号", "微信当前窗口", "登录", "微信登录",
        "语音通话", "视频通话", "详情", "群聊的聊天记录", "合并转发的聊天记录", "收藏详情",
        "消息详情", "资料设置", "朋友权限", "发现", "新建群聊", "选择联系人",
        "moments", "channels", "mini program", "settings", "preferences", "favorites",
    ]

    private static func isExplicitNonChatHeader(_ raw: String) -> Bool {
        let norm = TextSanitizer.normalizeTitle(raw)
        let lower = norm.lowercased()
        return explicitNonChatHeaders.contains(lower) || norm.hasSuffix("的聊天记录")
    }

    public struct ContainerMetrics: Equatable, Sendable {
        public let boxL: Int
        public let boxR: Int
        public let boxT: Int
        public let boxB: Int
        public let isTopClipped: Bool
        public let isBotClipped: Bool
        public let hasRightAccent: Bool
        public let hasInteriorVLine: Bool
        public let hasNestedNeutralZone: Bool
        public let hasInteriorGreen: Bool
        public let hasInteriorHDivider: Bool
        public let hasInteriorLeftColor: Bool
        public let targetLuma: Int
        public let displayScale: Double

        public init(
            boxL: Int,
            boxR: Int,
            boxT: Int,
            boxB: Int,
            isTopClipped: Bool,
            isBotClipped: Bool,
            hasRightAccent: Bool,
            hasInteriorVLine: Bool,
            hasNestedNeutralZone: Bool = false,
            hasInteriorGreen: Bool = false,
            hasInteriorHDivider: Bool = false,
            hasInteriorLeftColor: Bool = false,
            targetLuma: Int,
            displayScale: Double
        ) {
            self.boxL = boxL
            self.boxR = boxR
            self.boxT = boxT
            self.boxB = boxB
            self.isTopClipped = isTopClipped
            self.isBotClipped = isBotClipped
            self.hasRightAccent = hasRightAccent
            self.hasInteriorVLine = hasInteriorVLine
            self.hasNestedNeutralZone = hasNestedNeutralZone
            self.hasInteriorGreen = hasInteriorGreen
            self.hasInteriorHDivider = hasInteriorHDivider
            self.hasInteriorLeftColor = hasInteriorLeftColor
            self.targetLuma = targetLuma
            self.displayScale = displayScale
        }

        public var widthPt: Double {
            Double(max(0, boxR - boxL)) / max(1.0, displayScale)
        }

        public var heightPt: Double {
            Double(max(0, boxB - boxT)) / max(1.0, displayScale)
        }

        /// Real macOS WeChat link, file, and merged-forward cards stay compact even at large font scaling
        /// (measured ~299x181pt on zoomed WeChat 4.2.1; ~266x115pt at default font size).
        public var isCardSized: Bool {
            widthPt <= 340.0 && heightPt <= 225.0
        }
    }

    /// Detected non-text image/photo/screenshot bubble inside the chat pane (Plan A).
    public struct DetectedMediaRegion: Equatable, Sendable {
        public let boxL: Int
        public let boxR: Int
        public let boxT: Int
        public let boxB: Int
        public let side: BubbleSide
        public let isTopClipped: Bool
        public let isBottomClipped: Bool
        public let dHash: UInt64
        /// Quartz top-left normalized `[0...1]` rect inside the full WeChat window.
        public let windowNormalizedRect: CGRect
        /// Vision bottom-left normalized bounds inside the full window (for time/sender association).
        public let visionYTop: Double
        public let visionYBottom: Double
    }

    public struct ObsItem: Sendable {
        public var text: String
        public var x: Double
        public var y: Double
        public var w: Double
        public var h: Double
        public var confidence: Float
        public var isGreen: Bool
        public var surface: SurfaceKind
        public var container: ContainerMetrics?

        public init(
            text: String,
            x: Double,
            y: Double,
            w: Double,
            h: Double,
            confidence: Float,
            isGreen: Bool,
            surface: SurfaceKind = .unknown,
            container: ContainerMetrics? = nil
        ) {
            self.text = text
            self.x = x
            self.y = y
            self.w = w
            self.h = h
            self.confidence = confidence
            self.isGreen = isGreen
            self.surface = surface
            self.container = container
        }

        public func cleaned(header: Bool = false) -> ObsItem? {
            // Apple Vision emits 0.30 even for crisp mixed-script strings like "Codex 内测群 (23)" or "PR #128 已合并".
            // Non-bubble thumbnail noise is already rejected by `classifySurface`, so keep 0.30 floor for verified
            // surfaces and headers; allow single-char CJK replies ("嗯", "好") inside verified bubbles at >= 0.30.
            let minConf: Float = (header || surface == .greenBubble || surface == .peerBubble || surface == .canvas) ? 0.30 : 0.45
            guard confidence >= minConf else { return nil }
            var item = self
            item.text = TextSanitizer.sanitize(text, as: header ? .ocrTitle : .ocr)
            let memberCount = header && item.text.range(of: #"^[（(]\d+[）)]$"#, options: .regularExpression) != nil
            let verifiedBubble = (surface == .greenBubble || surface == .peerBubble)
            let isSingleCJK = item.text.unicodeScalars.count == 1
                && item.text.unicodeScalars.allSatisfy { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
            guard memberCount || item.text.unicodeScalars.count >= 2 || (verifiedBubble && isSingleCJK) || confidence >= 0.50 else { return nil }
            guard memberCount || OCRQuality.accepts(item.text, title: header) else { return nil }
            return item
        }
    }

    public struct RGBABuffer: Sendable {
        public let width: Int
        public let height: Int
        public let bytes: [UInt8]
        public let area: CGRect
        /// Display backing scale factor (`2.0` on Retina, `1.0` on non-Retina) resolved from window size or full image dimensions.
        public let displayScale: Double
        /// Dominant neutral background luminance of the chat pane (e.g. ~250 in WeChat 4.2.1 Light, ~245 in 3.x Light, ~25 in Dark).
        public let canvasLuma: Int

        public init?(cgImage: CGImage, area: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1), displayScale: Double? = nil) {
            let w = cgImage.width
            let h = cgImage.height
            guard w > 0, h > 0 else { return nil }
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let cs = CGColorSpaceCreateDeviceRGB()
            let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let ctx = CGContext(
                data: &buf, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: cs, bitmapInfo: info
            ) else { return nil }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            self.width = w
            self.height = h
            self.bytes = buf
            self.area = area
            if let displayScale, displayScale >= 1.0 {
                self.displayScale = displayScale
            } else {
                let fullW = area.width > 0.05 ? Double(w) / Double(area.width) : Double(w)
                let fullH = area.height > 0.05 ? Double(h) / Double(area.height) : Double(h)
                self.displayScale = (fullW >= 1500 || fullH >= 1200) ? 2.0 : 1.0
            }
            self.canvasLuma = Self.estimateCanvasLuma(bytes: buf, width: w, height: h)
        }

        private static func estimateCanvasLuma(bytes: [UInt8], width: Int, height: Int) -> Int {
            // Sample outer left & right canvas margins separately into 256-bin histograms.
            // If an undetected right-side panel disagrees with the left margin, prefer the left margin
            // (which sits directly inside the chat pane beside the sidebar border).
            var leftBins = [Int](repeating: 0, count: 256)
            var rightBins = [Int](repeating: 0, count: 256)
            var leftCount = 0
            var rightCount = 0
            let stepY = max(1, height / 120)
            let leftLo = max(0, Int(Double(width) * 0.004))
            let leftHi = max(leftLo + 1, Int(Double(width) * 0.020))
            let rightLo = max(0, Int(Double(width) * 0.974))
            let rightHi = min(width, max(rightLo + 1, Int(Double(width) * 0.990)))

            for y in stride(from: 0, to: height, by: stepY) {
                let rowBase = y * width
                for x in leftLo..<leftHi {
                    let idx = (rowBase + x) * 4
                    let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                    if max(r, max(g, b)) - min(r, min(g, b)) <= 12 {
                        leftBins[(r + g + b) / 3] += 1
                        leftCount += 1
                    }
                }
                for x in rightLo..<rightHi {
                    let idx = (rowBase + x) * 4
                    let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                    if max(r, max(g, b)) - min(r, min(g, b)) <= 12 {
                        rightBins[(r + g + b) / 3] += 1
                        rightCount += 1
                    }
                }
            }

            func peak(_ bins: [Int]) -> Int {
                var bestLuma = 250
                var bestCount = 0
                for v in 0..<256 where bins[v] > bestCount {
                    bestCount = bins[v]
                    bestLuma = v
                }
                return bestLuma
            }

            if leftCount >= 16 && rightCount >= 16 {
                let lPeak = peak(leftBins)
                let rPeak = peak(rightBins)
                if abs(lPeak - rPeak) > 3 {
                    return lPeak
                }
                var combined = [Int](repeating: 0, count: 256)
                for v in 0..<256 { combined[v] = leftBins[v] + rightBins[v] }
                return peak(combined)
            } else if leftCount >= 16 {
                return peak(leftBins)
            } else if rightCount >= 16 {
                return peak(rightBins)
            }

            // Fallback: full-pane exact 256-bin histogram when margins are unavailable
            var bins = [Int](repeating: 0, count: 256)
            let stepX = max(1, width / 60)
            for y in stride(from: 0, to: height, by: stepY) {
                let rowBase = y * width
                for x in stride(from: 0, to: width, by: stepX) {
                    let idx = (rowBase + x) * 4
                    let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                    if max(r, max(g, b)) - min(r, min(g, b)) <= 12 {
                        bins[(r + g + b) / 3] += 1
                    }
                }
            }
            return peak(bins)
        }

        @inline(__always)
        private static func isGreenPixel(r: Int, g: Int, b: Int) -> Bool {
            g >= 110 && (g - r) >= 20 && (g - b) >= 14
        }

        private func isPeerBubbleLuma(_ luma: Int, chroma: Int) -> Bool {
            // Real WeChat peer bubbles & cards (#EEEEF0, #FFFFFF, #2C2C2C, quote chips) are strictly neutral
            // (chroma <= 4-6 even across color profiles). Capping chroma at 8 rejects pastel stickers cleanly.
            guard chroma <= 8 else { return false }
            if canvasLuma >= 180 {
                // Light Mode: WeChat 4.2.1 gray peer bubbles (~236-242 on 250), WeChat 3.x / white cards (254-255 on 245-250),
                // and quoted reply chips (~226-236). Rejects dark screenshots (luma < 218).
                return luma >= 218 && abs(luma - canvasLuma) >= 4
            } else if canvasLuma <= 70 {
                // Dark Mode: dark gray peer bubbles (~38-68 on 17-28 canvas). Rejects bright screenshots (luma > 88).
                return luma >= canvasLuma + 8 && luma <= 88
            }
            return false
        }

        /// Classifies the immediate surrounding background of an OCR box (in local `0...1` crop coords)
        /// into a WeChat green bubble, neutral peer bubble, bare chat canvas, or non-bubble media/image.
        public func classifySurface(bbox: CGRect) -> SurfaceKind {
            classifySurfaceWithContainer(bbox: bbox).surface
        }

        struct ContainerCacheKey: Hashable {
            let boxL: Int
            let boxR: Int
            let boxT: Int
            let boxB: Int
            let isGreen: Bool
            let targetLuma: Int
        }

        public func classifySurfaceWithContainer(bbox: CGRect) -> (surface: SurfaceKind, container: ContainerMetrics?) {
            var unusedCache: [ContainerCacheKey: ContainerMetrics?] = [:]
            return classifySurfaceWithContainer(bbox: bbox, cache: &unusedCache)
        }

        func classifySurfaceWithContainer(
            bbox: CGRect,
            cache: inout [ContainerCacheKey: ContainerMetrics?]
        ) -> (surface: SurfaceKind, container: ContainerMetrics?) {
            let leftPx = Int(bbox.minX * Double(width))
            let rightPx = Int(bbox.maxX * Double(width))
            let topPx = Int((1.0 - bbox.maxY) * Double(height))
            let botPx = Int((1.0 - bbox.minY) * Double(height))
            let midX = (leftPx + rightPx) / 2
            let midY = (topPx + botPx) / 2
            let boxH = max(1, botPx - topPx)
            let boxW = max(1, rightPx - leftPx)
            let padX = max(4, min(10, width / 180))
            let padY = max(3, min(8, height / 180))

            let leftProbes = [
                (leftPx - padX, topPx + boxH / 4),
                (leftPx - padX, midY),
                (leftPx - padX, botPx - boxH / 4),
            ]
            let rightProbes = [
                (rightPx + padX, topPx + boxH / 4),
                (rightPx + padX, midY),
                (rightPx + padX, botPx - boxH / 4),
            ]
            let vertProbes = [
                (leftPx + boxW / 4, topPx - padY),
                (rightPx - boxW / 4, topPx - padY),
                (leftPx + boxW / 4, botPx + padY),
                (rightPx - boxW / 4, botPx + padY),
                (midX, topPx - padY),
                (midX, botPx + padY),
            ]

            typealias Sample = (r: Int, g: Int, b: Int, luma: Int, chroma: Int, isGreen: Bool)
            func sample(_ pts: [(Int, Int)]) -> [Sample] {
                var out: [Sample] = []
                out.reserveCapacity(pts.count)
                for (px, py) in pts {
                    guard px >= 0, px < width, py >= 0, py < height else { continue }
                    let idx = (py * width + px) * 4
                    let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                    let luma = (r + g + b) / 3
                    let chroma = max(r, max(g, b)) - min(r, min(g, b))
                    out.append((r, g, b, luma, chroma, Self.isGreenPixel(r: r, g: g, b: b)))
                }
                return out
            }

            func medianInt(_ sorted: [Int]) -> Int {
                let n = sorted.count
                if n % 2 == 1 { return sorted[n / 2] }
                return (sorted[n / 2 - 1] + sorted[n / 2]) / 2
            }

            let leftSamples = sample(leftProbes)
            let rightSamples = sample(rightProbes)
            let sideSamples = leftSamples + rightSamples
            let vertSamples = sample(vertProbes)
            let allSamples = sideSamples + vertSamples
            guard !allSamples.isEmpty else { return (.nonBubble, nil) }

            let greenHits = allSamples.filter(\.isGreen).count
            let greenThreshold = allSamples.count >= 6 ? 3 : 2
            if greenHits >= greenThreshold {
                if let metrics = coherentBubbleContainer(bbox: bbox, isGreen: true, expectedLuma: nil, cache: &cache) {
                    return (.greenBubble, metrics)
                }
                return (.nonBubble, nil)
            }

            // Prefer left/right side probes so tightly packed multi-line bubbles never get skewed by
            // adjacent-line text ink above or below the current line.
            let primary = sideSamples.count >= 4 ? sideSamples : allSamples
            let lumas = primary.map(\.luma).sorted()
            let chromas = primary.map(\.chroma).sorted()
            let medLuma = medianInt(lumas)
            let medChroma = medianInt(chromas)
            let q1 = lumas[lumas.count / 4]
            let q3 = lumas[(lumas.count * 3) / 4]
            let iqrSpread = q3 - q1

            // Keep Light Mode canvas tolerance tight (±3) so #FFFFFF (255) cards on #FAFAFA (250) stay `.peerBubble`;
            // Dark Mode peer bubbles start at canvas+8, so ±4 safely tolerates anti-aliased small gray nicknames.
            let canvasLumaTol = canvasLuma <= 70 ? 4 : 3

            // Link/article cards often have clean uniform bubble padding on one side and a colorful thumbnail
            // or neutral icon on the opposite side; group sender labels sit right beside a colorful peer avatar
            // on the left with pure uniform canvas on the right + top/bottom. Match `iqrSpread > 12` to `fillTol = 7`.
            if medChroma > 12 || iqrSpread > 12 {
                for oneSide in [leftSamples, rightSamples] where oneSide.count == 3 {
                    let sLumas = oneSide.map(\.luma).sorted()
                    let sChromas = oneSide.map(\.chroma).sorted()
                    let sSpread = sLumas[2] - sLumas[0]
                    if sSpread <= 12, sChromas[1] <= 8, isPeerBubbleLuma(sLumas[1], chroma: sChromas[1]) {
                        let matchingVert = vertSamples.filter { $0.chroma <= 10 && abs($0.luma - sLumas[1]) <= 10 }.count
                        if matchingVert >= 2 {
                            if let metrics = coherentBubbleContainer(bbox: bbox, isGreen: false, expectedLuma: sLumas[1], cache: &cache) {
                                return (.peerBubble, metrics)
                            }
                            return (.nonBubble, nil)
                        }
                    }
                }
                if rightSamples.count == 3 {
                    let rLumas = rightSamples.map(\.luma).sorted()
                    let rChromas = rightSamples.map(\.chroma).sorted()
                    if (rLumas[2] - rLumas[0]) <= 8, rChromas[1] <= 12, abs(rLumas[1] - canvasLuma) <= canvasLumaTol {
                        let canvasVert = vertSamples.filter { $0.chroma <= 12 && abs($0.luma - canvasLuma) <= max(4, canvasLumaTol) }.count
                        if canvasVert >= 2 {
                            return (.canvas, nil)
                        }
                    }
                }
                return (.nonBubble, nil)
            }

            // Bare chat canvas background (used for centered timestamps & group sender names above bubbles).
            if abs(medLuma - canvasLuma) <= canvasLumaTol {
                let colorfulSides = allSamples.filter { $0.chroma > 35 }.count
                if colorfulSides >= 2 { return (.nonBubble, nil) }
                return (.canvas, nil)
            }

            guard isPeerBubbleLuma(medLuma, chroma: medChroma) else { return (.nonBubble, nil) }
            if let metrics = coherentBubbleContainer(bbox: bbox, isGreen: false, expectedLuma: medLuma, cache: &cache) {
                return (.peerBubble, metrics)
            }
            return (.nonBubble, nil)
        }

        /// Returns `true` if a container has saturated colorful chrome (e.g. macOS terminal traffic-light dots
        /// or banner badges) strictly in the top-left strip above the first OCR line.
        public func hasTopLeftChromeAboveText(container: ContainerMetrics, firstTextTopPx: Int) -> Bool {
            let yLo = max(0, container.boxT + Int((2.0 * displayScale).rounded()))
            let yHi = min(height - 1, min(firstTextTopPx - max(2, Int(displayScale.rounded())), container.boxT + Int((26.0 * displayScale).rounded())))
            guard yHi > yLo else { return false }
            let xLo = max(0, container.boxL + Int((4.0 * displayScale).rounded()))
            let xHi = min(container.boxR - 1, container.boxL + Int((64.0 * displayScale).rounded()))
            guard xHi > xLo else { return false }
            let step = max(1, Int(displayScale.rounded()))
            var coloredHits = 0
            for y in stride(from: yLo, through: yHi, by: step) {
                let rowBase = y * width
                for x in stride(from: xLo, through: xHi, by: step) {
                    let idx = (rowBase + x) * 4
                    let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                    if max(r, max(g, b)) - min(r, min(g, b)) >= 45 {
                        coloredHits += 1
                        if coloredHits >= 6 { return true }
                    }
                }
            }
            return false
        }

        /// Expands outward from an OCR observation to its enclosing non-canvas rectangle and verifies that
        /// the container is a single uniform WeChat bubble (or clean link/file card) rather than a photo or
        /// light/dark screenshot thumbnail containing multiple UI colors/regions.
        private func coherentBubbleContainer(
            bbox: CGRect,
            isGreen: Bool,
            expectedLuma: Int?,
            cache: inout [ContainerCacheKey: ContainerMetrics?]
        ) -> ContainerMetrics? {
            let lx = max(0, min(width - 1, Int(bbox.minX * Double(width))))
            let rx = max(0, min(width - 1, Int(bbox.maxX * Double(width))))
            let ty = max(0, min(height - 1, Int((1.0 - bbox.maxY) * Double(height))))
            let by = max(0, min(height - 1, Int((1.0 - bbox.minY) * Double(height))))
            guard rx > lx, by > ty else { return nil }

            @inline(__always)
            func isCanvasPixel(_ x: Int, _ y: Int) -> Bool {
                let i = (y * width + x) * 4
                let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
                return max(r, max(g, b)) - min(r, min(g, b)) <= 12 && abs((r + g + b) / 3 - canvasLuma) <= 3
            }

            func rowIsCanvas(_ y: Int, _ x0: Int, _ x1: Int) -> Bool {
                let lo = max(0, min(width - 1, x0))
                let hi = max(lo, min(width - 1, x1))
                let step = max(1, (hi - lo) / 16)
                var hits = 0, tot = 0
                for x in stride(from: lo, through: hi, by: step) {
                    if isCanvasPixel(x, y) { hits += 1 }
                    tot += 1
                }
                return tot > 0 && hits * 100 >= tot * 88
            }

            func colIsCanvas(_ x: Int, _ y0: Int, _ y1: Int) -> Bool {
                let lo = max(0, min(height - 1, y0))
                let hi = max(lo, min(height - 1, y1))
                let step = max(1, (hi - lo) / 16)
                var hits = 0, tot = 0
                for y in stride(from: lo, through: hi, by: step) {
                    if isCanvasPixel(x, y) { hits += 1 }
                    tot += 1
                }
                return tot > 0 && hits * 100 >= tot * 88
            }

            let maxScanX = width
            let maxScanY = height
            var boxL = lx, boxR = rx, boxT = ty, boxB = by

            // Pass 1: expand horizontally along the observation's own rows
            var streak = 0
            for x in stride(from: lx, through: max(0, lx - maxScanX), by: -2) {
                if colIsCanvas(x, ty, by) {
                    streak += 1
                    if streak >= 2 { boxL = min(lx, x + 4); break }
                } else {
                    streak = 0
                    boxL = x
                }
            }
            streak = 0
            for x in stride(from: rx, through: min(width - 1, rx + maxScanX), by: 2) {
                if colIsCanvas(x, ty, by) {
                    streak += 1
                    if streak >= 2 { boxR = max(rx, x - 4); break }
                } else {
                    streak = 0
                    boxR = x
                }
            }

            // Pass 2: expand vertically across [boxL...boxR] (step 1 on 1x displays so tight 2-3px gaps above
            // quote chips are never bridged).
            let stepY = displayScale < 1.5 ? 1 : 2
            streak = 0
            for y in stride(from: ty, through: max(0, ty - maxScanY), by: -stepY) {
                if rowIsCanvas(y, boxL, boxR) {
                    streak += 1
                    if streak >= 2 { boxT = min(ty, y + stepY * 2); break }
                } else {
                    streak = 0
                    boxT = y
                }
            }
            streak = 0
            for y in stride(from: by, through: min(height - 1, by + maxScanY), by: stepY) {
                if rowIsCanvas(y, boxL, boxR) {
                    streak += 1
                    if streak >= 2 { boxB = max(by, y - stepY * 2); break }
                } else {
                    streak = 0
                    boxB = y
                }
            }

            // Pass 3: refine horizontal bounds across the full vertical span [boxT...boxB]
            streak = 0
            for x in stride(from: boxL, through: max(0, boxL - maxScanX), by: -2) {
                if colIsCanvas(x, boxT, boxB) {
                    streak += 1
                    if streak >= 2 { boxL = min(lx, x + 4); break }
                } else {
                    streak = 0
                    boxL = x
                }
            }
            streak = 0
            for x in stride(from: boxR, through: min(width - 1, boxR + maxScanX), by: 2) {
                if colIsCanvas(x, boxT, boxB) {
                    streak += 1
                    if streak >= 2 { boxR = max(rx, x - 4); break }
                } else {
                    streak = 0
                    boxR = x
                }
            }

            // Reject unclipped shrunken mini-bubbles inside same-theme WeChat-in-WeChat screenshots:
            // real macOS WeChat single-line bubbles are ~36-46pt tall and quote chips ~26-30pt;
            // shrunk mini-bubbles inside a screenshot thumbnail are only ~18-22pt tall.
            let isTopClipped = (boxT <= 4)
            let isBotClipped = (boxB >= height - 5)
            let minUnclippedBoxH = Int((23.0 * displayScale).rounded())
            if !isTopClipped && !isBotClipped && (boxB - boxT) < minUnclippedBoxH {
                return nil
            }

            // Real macOS WeChat bubbles & cards always anchor directly beside either the left peer-avatar gutter
            // or the right self-avatar gutter (`detectPaneRight` already excludes an open right-side drawer).
            // Reject green bubbles inside left-side screenshots and floating mid-pane bubbles inside same-theme
            // WeChat-in-WeChat screenshots, while keeping enough headroom (145pt) for compact Retina popouts
            // when callers omit `windowFrameSize`.
            let paneWidthPt = Double(width) / max(1.0, displayScale)
            let boxLeftPt = Double(boxL) / max(1.0, displayScale)
            let boxRightInsetPt = Double(max(0, width - boxR)) / max(1.0, displayScale)
            let maxGutterInsetPt = min(145.0, max(105.0, paneWidthPt * 0.26))
            if isGreen {
                if boxRightInsetPt > maxGutterInsetPt {
                    return nil
                }
            } else if paneWidthPt >= 360.0 {
                if boxLeftPt > maxGutterInsetPt && boxRightInsetPt > maxGutterInsetPt {
                    return nil
                }
            }

            let isLightTheme = canvasLuma >= 180
            let targetLuma = expectedLuma ?? (isLightTheme ? 238 : 46)
            let cacheKey = ContainerCacheKey(
                boxL: boxL >> 2,
                boxR: boxR >> 2,
                boxT: boxT >> 2,
                boxB: boxB >> 2,
                isGreen: isGreen,
                targetLuma: targetLuma
            )
            if let cached = cache[cacheKey] {
                return cached
            }

            // Sample a 10x10 interior grid inside the enclosing non-canvas box and check fill homogeneity.
            // Inset slightly more on the right edge of green bubbles so a ~6pt pointer tail does not skew col 9.
            let insetL = min(Int((3.0 * displayScale).rounded()), max(1, (boxR - boxL) / 10))
            let insetR = isGreen ? min(Int((7.0 * displayScale).rounded()), max(2, (boxR - boxL) / 8)) : insetL
            let insetY = min(Int((3.0 * displayScale).rounded()), max(1, (boxB - boxT) / 10))
            let iL = min(boxR, boxL + insetL)
            let iR = max(iL, boxR - insetR)
            let iT = min(boxB, boxT + insetY)
            let iB = max(iT, boxB - insetY)

            var pureFill = 0
            var fillOrInk = 0
            // Keep single-tone fill tolerance tight (±7 luma) so multi-shade WeChat screenshots
            // (e.g. iOS #EDEDED canvas + #FFFFFF inner bubbles, macOS #F5F5F5 + #FFFFFF, or Dark #191919 + #2C2C2C)
            // never merge distinct background zones into one fake "pure fill".
            let fillTol = 7

            for gy in 0..<10 {
                let py = iT + (iB - iT) * gy / 9
                let rowBase = py * width
                for gx in 0..<10 {
                    let px = iL + (iR - iL) * gx / 9
                    let idx = (rowBase + px) * 4
                    let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                    let luma = (r + g + b) / 3
                    let chroma = max(r, max(g, b)) - min(r, min(g, b))
                    let isLinkBlue = (b >= g && b > r + 12)

                    if isGreen {
                        if Self.isGreenPixel(r: r, g: g, b: b) {
                            pureFill += 1
                            fillOrInk += 1
                        } else if (g >= r - 8 && g >= b - 8 && luma <= 165)
                            || (chroma <= 22 && (luma <= 115 || (!isLightTheme && luma >= 175)))
                            || isLinkBlue
                        {
                            fillOrInk += 1
                        }
                    } else {
                        if chroma <= 10 && abs(luma - targetLuma) <= fillTol {
                            pureFill += 1
                            fillOrInk += 1
                        } else if isLightTheme {
                            if (chroma <= 26 || isLinkBlue) && luma < targetLuma - fillTol {
                                fillOrInk += 1
                            }
                        } else {
                            if (chroma <= 26 || isLinkBlue) && luma > targetLuma + fillTol {
                                fillOrInk += 1
                            }
                        }
                    }
                }
            }

            // Inner-perimeter fill purity sampled along interior edge fractions (1/8..7/8, avoiding double-counting
            // rounded corners and excluding any viewport-clipped top/bottom edge):
            // - Real text bubbles (even short emoji bubbles like "收到👍") have uniform bubble fill all around (>= 82%)
            // - Real link/file cards (#FFFFFF with right thumbnail/icon) have uniform fill on top/left/bottom (>= 60%)
            // - Monochrome B&W screenshots with dark topbar/sidebar or multi-panel screenshots fail perimeter purity!
            let pInsetL = min(Int((2.5 * displayScale).rounded()), max(1, (boxR - boxL) / 12))
            let pInsetR = isGreen ? min(Int((6.0 * displayScale).rounded()), max(2, (boxR - boxL) / 8)) : pInsetL
            let pInsetY = min(Int((2.5 * displayScale).rounded()), max(1, (boxB - boxT) / 12))
            let pL = min(boxR, boxL + pInsetL)
            let pR = max(pL, boxR - pInsetR)
            let pT = min(boxB, boxT + pInsetY)
            let pB = max(pT, boxB - pInsetY)

            @inline(__always)
            func matchesPureFill(_ px: Int, _ py: Int) -> Bool {
                let idx = (py * width + px) * 4
                let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                if isGreen {
                    return Self.isGreenPixel(r: r, g: g, b: b)
                }
                let luma = (r + g + b) / 3
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                return chroma <= 10 && abs(luma - targetLuma) <= fillTol
            }

            var perimeterPure = 0
            var perimeterTotal = 0
            for k in 1...7 {
                let xk = pL + (pR - pL) * k / 8
                let yk = pT + (pB - pT) * k / 8
                if !isTopClipped {
                    if matchesPureFill(xk, pT) { perimeterPure += 1 }
                    perimeterTotal += 1
                }
                if !isBotClipped {
                    if matchesPureFill(xk, pB) { perimeterPure += 1 }
                    perimeterTotal += 1
                }
                if matchesPureFill(pL, yk) { perimeterPure += 1 }
                if matchesPureFill(pR, yk) { perimeterPure += 1 }
                perimeterTotal += 2
            }

            let perimPct = perimeterTotal > 0 ? (perimeterPure * 100) / perimeterTotal : 100

            // Slim single-line bubble with colorful emoji (e.g. "收到👍", "太棒了🔥"): interior emojis can take
            // ~20-30% of a compact box, but all inner borders remain pure single bubble fill (>= 82%).
            let maxCompactBoxH = Int((58.0 * displayScale).rounded())
            let accepted: Bool
            if (boxB - boxT) <= maxCompactBoxH && perimPct >= 82 && pureFill >= 42 {
                accepted = true
            } else if isGreen {
                accepted = perimPct >= 68 && pureFill >= 52 && fillOrInk >= 80
            } else {
                accepted = perimPct >= 60 && pureFill >= 48 && fillOrInk >= 78
            }
            guard accepted else {
                cache.updateValue(nil, forKey: cacheKey)
                return nil
            }

            // Compute extra card vs screenshot signals for non-green containers:
            // - right-side colorful icon/thumb for compact link/file cards
            // - interior vertical border lines (B&W document/table/Slack unfurl screenshots)
            // - nested flat neutral sub-boxes at a distinct luminance (iOS/macOS WeChat-in-WeChat & UI screenshots)
            // - embedded green bubble patches inside a non-green container
            // - interior full-width horizontal chrome/header dividers
            // - left-edge colorful avatar/thumbnail blocks (WeChat group / Slack screenshots)
            var hasRightAccent = false
            var hasInteriorVLine = false
            var hasNestedNeutralZone = false
            var hasInteriorGreen = false
            var hasInteriorHDivider = false
            var hasInteriorLeftColor = false

            let boxWPt = Double(max(0, boxR - boxL)) / max(1.0, displayScale)
            let boxHPt = Double(max(0, boxB - boxT)) / max(1.0, displayScale)
            let isCardSized = (boxWPt <= 340.0 && boxHPt <= 225.0)
            let cardIconMinX = boxL + ((boxR - boxL) * 66) / 100
            let cardIconMinY = boxT + ((boxB - boxT) * 16) / 100
            let cardIconMaxY = boxT + ((boxB - boxT) * 86) / 100

            if !isGreen && boxWPt >= 140.0 && boxHPt >= 65.0 {
                if boxWPt >= 160.0 {
                    let rX0 = boxL + ((boxR - boxL) * 68) / 100
                    let rX1 = max(rX0, boxR - Int((6.0 * displayScale).rounded()))
                    let rY0 = boxT + Int((10.0 * displayScale).rounded())
                    let rY1 = max(rY0, boxB - Int((10.0 * displayScale).rounded()))
                    let rStep = max(2, Int((3.0 * displayScale).rounded()))
                    var rightColorHits = 0
                    for y in stride(from: rY0, through: rY1, by: rStep) {
                        let rowBase = y * width
                        for x in stride(from: rX0, through: rX1, by: rStep) {
                            let idx = (rowBase + x) * 4
                            let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                            if max(r, max(g, b)) - min(r, min(g, b)) >= 35 {
                                rightColorHits += 1
                                if rightColorHits >= 12 { hasRightAccent = true; break }
                            }
                        }
                        if hasRightAccent { break }
                    }
                }

                // 1) Embedded green bubble patch inside a non-green container (>= 36pt horizontal green run),
                // excluding only the compact lower-right thumbnail zone on card-sized link/file cards.
                if boxHPt >= 80.0 {
                    let gMinRun = Int((36.0 * displayScale).rounded())
                    let gStepX = max(1, Int((2.0 * displayScale).rounded()))
                    let gStepY = max(2, Int((4.0 * displayScale).rounded()))
                    let gLoX = min(boxR, boxL + Int((4.0 * displayScale).rounded()))
                    let gHiX = max(gLoX, boxR - Int((4.0 * displayScale).rounded()))
                    let gLoY = min(boxB, boxT + Int((4.0 * displayScale).rounded()))
                    let gHiY = max(gLoY, boxB - Int((4.0 * displayScale).rounded()))
                    outerG: for y in stride(from: gLoY, through: gHiY, by: gStepY) {
                        let rowBase = y * width
                        var run = 0
                        for x in stride(from: gLoX, through: gHiX, by: gStepX) {
                            if isCardSized && x >= cardIconMinX && y >= cardIconMinY && y <= cardIconMaxY {
                                run = 0
                                continue
                            }
                            let idx = (rowBase + x) * 4
                            if Self.isGreenPixel(r: Int(bytes[idx]), g: Int(bytes[idx + 1]), b: Int(bytes[idx + 2])) {
                                run += gStepX
                                if run >= gMinRun {
                                    hasInteriorGreen = true
                                    break outerG
                                }
                            } else {
                                run = 0
                            }
                        }
                    }
                }

                // 2) Nested broad flat neutral sub-box (>= 28pt x 12pt) at a distinct luminance (|luma - targetLuma| >= 9):
                // catches WeChat-in-WeChat inner bubbles (#FFFFFF on #EDEDED/#F5F5F5, #2C2C2C on #191919),
                // screenshot header/input bars, and Slack/Web embedded cards without ever matching crisp text strokes.
                if !hasInteriorGreen && boxWPt >= 150.0 && boxHPt >= 85.0 {
                    let patchW = Int((28.0 * displayScale).rounded())
                    let patchH = Int((12.0 * displayScale).rounded())
                    let nStepX = max(4, Int((10.0 * displayScale).rounded()))
                    let nStepY = max(4, Int((8.0 * displayScale).rounded()))
                    let nLoX = boxL + Int((6.0 * displayScale).rounded())
                    let nHiX = boxR - Int((6.0 * displayScale).rounded()) - patchW
                    let nLoY = boxT + Int((6.0 * displayScale).rounded())
                    let nHiY = boxB - Int((6.0 * displayScale).rounded()) - patchH
                    if nHiX >= nLoX && nHiY >= nLoY {
                        outerN: for y in stride(from: nLoY, through: nHiY, by: nStepY) {
                            for x in stride(from: nLoX, through: nHiX, by: nStepX) {
                                if isCardSized && (x + patchW) >= cardIconMinX && y <= cardIconMaxY && (y + patchH) >= cardIconMinY {
                                    continue
                                }
                                var minL = 255
                                var maxL = 0
                                var sumL = 0
                                var neutralOK = true
                                for sy in 0..<3 {
                                    let py = y + (patchH * sy) / 2
                                    let rowBase = py * width
                                    for sx in 0..<4 {
                                        let px = x + (patchW * sx) / 3
                                        let idx = (rowBase + px) * 4
                                        let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                                        if max(r, max(g, b)) - min(r, min(g, b)) > 12 {
                                            neutralOK = false
                                            break
                                        }
                                        let lum = (r + g + b) / 3
                                        if lum < minL { minL = lum }
                                        if lum > maxL { maxL = lum }
                                        sumL += lum
                                    }
                                    if !neutralOK || (maxL - minL) > 4 { break }
                                }
                                if neutralOK && (maxL - minL) <= 4 {
                                    let meanL = sumL / 12
                                    if abs(meanL - targetLuma) >= 9 {
                                        hasNestedNeutralZone = true
                                        break outerN
                                    }
                                }
                            }
                        }
                    }
                }

                // 3) Interior full-width horizontal chrome/header divider line (>= 86% of container width,
                //    AND extending into the outer bubble padding margins where typed `────` text cannot reach):
                //    real link/file/forward cards place their footer hairline within ~50pt of `boxB` (anchor
                //    exclusion from `boxB` so top-clipped real cards are never dropped!).
                if !hasInteriorGreen && !hasNestedNeutralZone && boxWPt >= 160.0 && boxHPt >= 95.0 {
                    let hMarginX = Int((3.0 * displayScale).rounded())
                    let hLoX = min(boxR, boxL + hMarginX)
                    let hHiX = max(hLoX, boxR - hMarginX)
                    let hSpan = hHiX - hLoX
                    let offY = max(2, Int((3.0 * displayScale).rounded()))
                    let hLoY = boxT + Int((14.0 * displayScale).rounded())
                    let cardFooterGuardY = boxB - Int((52.0 * displayScale).rounded())
                    let hHiY = isCardSized
                        ? min(boxB - offY - 1, min(cardFooterGuardY, boxT + ((boxB - boxT) * 62) / 100))
                        : (boxB - Int((14.0 * displayScale).rounded()))
                    if hSpan >= Int((100.0 * displayScale).rounded()) && hHiY > hLoY {
                        let sampleN = 28
                        var cVals = [Int](repeating: 0, count: sampleN)
                        let edgeMarginX = Int((6.0 * displayScale).rounded())
                        let leftEdgeX = min(boxR, boxL + edgeMarginX)
                        let rightEdgeX = max(boxL, boxR - edgeMarginX)
                        for y in hLoY...hHiY {
                            guard y - offY >= boxT, y + offY <= boxB else { continue }
                            let rowBase = y * width
                            let upBase = (y - offY) * width
                            let dnBase = (y + offY) * width
                            // Verify the divider extends into both outer padding margins (excluding typed `────` text rules)
                            let lci = (rowBase + leftEdgeX) * 4, lui = (upBase + leftEdgeX) * 4, ldi = (dnBase + leftEdgeX) * 4
                            let rci = (rowBase + rightEdgeX) * 4, rui = (upBase + rightEdgeX) * 4, rdi = (dnBase + rightEdgeX) * 4
                            let lcL = (Int(bytes[lci]) + Int(bytes[lci + 1]) + Int(bytes[lci + 2])) / 3
                            let luL = (Int(bytes[lui]) + Int(bytes[lui + 1]) + Int(bytes[lui + 2])) / 3
                            let ldL = (Int(bytes[ldi]) + Int(bytes[ldi + 1]) + Int(bytes[ldi + 2])) / 3
                            let rcL = (Int(bytes[rci]) + Int(bytes[rci + 1]) + Int(bytes[rci + 2])) / 3
                            let ruL = (Int(bytes[rui]) + Int(bytes[rui + 1]) + Int(bytes[rui + 2])) / 3
                            let rdL = (Int(bytes[rdi]) + Int(bytes[rdi + 1]) + Int(bytes[rdi + 2])) / 3
                            let leftIsEdge = (abs(lcL - luL) >= 5 && abs(lcL - ldL) >= 5) || abs(luL - ldL) >= 9
                            let rightIsEdge = (abs(rcL - ruL) >= 5 && abs(rcL - rdL) >= 5) || abs(ruL - rdL) >= 9
                            guard leftIsEdge && rightIsEdge else { continue }

                            var hairlineHits = 0
                            var stepHits = 0
                            for s in 0..<sampleN {
                                let x = hLoX + (hSpan * s) / max(1, sampleN - 1)
                                let ci = (rowBase + x) * 4
                                let ui = (upBase + x) * 4
                                let di = (dnBase + x) * 4
                                let cL = (Int(bytes[ci]) + Int(bytes[ci + 1]) + Int(bytes[ci + 2])) / 3
                                let uL = (Int(bytes[ui]) + Int(bytes[ui + 1]) + Int(bytes[ui + 2])) / 3
                                let dL = (Int(bytes[di]) + Int(bytes[di + 1]) + Int(bytes[di + 2])) / 3
                                cVals[s] = cL
                                if abs(cL - uL) >= 5 && abs(cL - dL) >= 5 {
                                    hairlineHits += 1
                                } else if abs(uL - dL) >= 9 && (abs(cL - uL) <= 2 || abs(cL - dL) <= 2) {
                                    stepHits += 1
                                }
                            }
                            cVals.sort()
                            let medC = cVals[sampleN / 2]
                            var uniformC = 0
                            for v in cVals where abs(v - medC) <= 3 { uniformC += 1 }
                            if uniformC * 100 >= sampleN * 88 && (hairlineHits + stepHits) * 100 >= sampleN * 86 {
                                hasInteriorHDivider = true
                                break
                            }
                        }
                    }
                }

                // 4) Interior vertical border lines (>= 42pt tall, flanked by uniform fill on both sides):
                // occurs in B&W document/table screenshots and Slack URL unfurl bars; never exempted on tall non-card boxes.
                if !hasInteriorGreen && !hasNestedNeutralZone && !hasInteriorHDivider
                    && (!hasRightAccent || !isCardSized) && boxHPt >= 95.0
                {
                    let vMarginX = Int((6.0 * displayScale).rounded())
                    let vMarginY = Int((10.0 * displayScale).rounded())
                    let vLoX = min(boxR, boxL + vMarginX)
                    let vHiX = max(vLoX, boxR - vMarginX)
                    let vLoY = min(boxB, boxT + vMarginY)
                    let vHiY = max(vLoY, boxB - vMarginY)
                    let minRunPx = Int((42.0 * displayScale).rounded())
                    let sideOff = max(2, Int((3.0 * displayScale).rounded()))
                    let xStep = max(1, Int(displayScale.rounded()))
                    let yStep = max(1, Int((2.0 * displayScale).rounded()))
                    outerV: for x in stride(from: vLoX, through: vHiX, by: xStep) {
                        guard x - sideOff >= boxL, x + sideOff <= boxR else { continue }
                        var run = 0
                        for y in stride(from: vLoY, through: vHiY, by: yStep) {
                            let cIdx = (y * width + x) * 4
                            let cLuma = (Int(bytes[cIdx]) + Int(bytes[cIdx + 1]) + Int(bytes[cIdx + 2])) / 3
                            let lIdx = (y * width + x - sideOff) * 4
                            let lLuma = (Int(bytes[lIdx]) + Int(bytes[lIdx + 1]) + Int(bytes[lIdx + 2])) / 3
                            let rIdx = (y * width + x + sideOff) * 4
                            let rLuma = (Int(bytes[rIdx]) + Int(bytes[rIdx + 1]) + Int(bytes[rIdx + 2])) / 3
                            if abs(cLuma - targetLuma) >= 12 && abs(lLuma - targetLuma) <= 8 && abs(rLuma - targetLuma) <= 8 {
                                run += yStep
                                if run >= minRunPx {
                                    hasInteriorVLine = true
                                    break outerV
                                }
                            } else {
                                run = 0
                            }
                        }
                    }
                }

                // 5) Left-edge colorful avatar/thumbnail blocks (Slack & WeChat group screenshots):
                // excludes compact card footers (e.g. small 14pt Xiaohongshu badge at card bottom) and link-blue ink.
                if !hasInteriorGreen && !hasNestedNeutralZone && !hasInteriorHDivider && !hasInteriorVLine
                    && boxWPt >= 160.0 && boxHPt >= 90.0
                {
                    let avSize = Int((20.0 * displayScale).rounded())
                    let lLoX = boxL + Int((4.0 * displayScale).rounded())
                    let lHiX = min(boxR - avSize, boxL + Int((50.0 * displayScale).rounded()) - avSize)
                    let lLoY = boxT + Int((6.0 * displayScale).rounded())
                    let lHiY = (isCardSized ? (boxB - Int((36.0 * displayScale).rounded())) : (boxB - Int((6.0 * displayScale).rounded()))) - avSize
                    let stepA = max(3, Int((6.0 * displayScale).rounded()))
                    if lHiX >= lLoX && lHiY >= lLoY {
                        outerA: for y in stride(from: lLoY, through: lHiY, by: stepA) {
                            for x in stride(from: lLoX, through: lHiX, by: stepA) {
                                var colorHits = 0
                                for sy in 0..<4 {
                                    let py = y + (avSize * sy) / 3
                                    let rowBase = py * width
                                    for sx in 0..<4 {
                                        let px = x + (avSize * sx) / 3
                                        let idx = (rowBase + px) * 4
                                        let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                                        let chroma = max(r, max(g, b)) - min(r, min(g, b))
                                        let isLinkBlue = (b >= g && b > r + 12 && r < 140)
                                        if chroma >= 38 && !isLinkBlue {
                                            colorHits += 1
                                        }
                                    }
                                }
                                if colorHits >= 9 {
                                    hasInteriorLeftColor = true
                                    break outerA
                                }
                            }
                        }
                    }
                }
            }

            let result = ContainerMetrics(
                boxL: boxL,
                boxR: boxR,
                boxT: boxT,
                boxB: boxB,
                isTopClipped: isTopClipped,
                isBotClipped: isBotClipped,
                hasRightAccent: hasRightAccent,
                hasInteriorVLine: hasInteriorVLine,
                hasNestedNeutralZone: hasNestedNeutralZone,
                hasInteriorGreen: hasInteriorGreen,
                hasInteriorHDivider: hasInteriorHDivider,
                hasInteriorLeftColor: hasInteriorLeftColor,
                targetLuma: targetLuma,
                displayScale: displayScale
            )
            cache[cacheKey] = result
            return result
        }

        public func isGreenBubble(bbox: CGRect) -> Bool {
            classifySurface(bbox: bbox) == .greenBubble
        }

        public func hasBubbleGap(prevBox: CGRect, nextBox: CGRect, isGreen: Bool) -> Bool {
            guard area.width > 0, area.height > 0 else { return false }
            let overlapLo = max(prevBox.minX, nextBox.minX)
            let overlapHi = min(prevBox.maxX, nextBox.maxX)
            let xLo = overlapHi > overlapLo ? overlapLo : nextBox.minX
            let xHi = overlapHi > overlapLo ? overlapHi : nextBox.maxX
            guard xHi > xLo else { return true }

            let localYTop = (prevBox.minY - area.minY) / area.height
            let localYBot = (nextBox.maxY - area.minY) / area.height
            let rawStart = max(0, min(height - 1, Int((1.0 - localYTop) * Double(height))))
            let rawEnd = max(0, min(height - 1, Int((1.0 - localYBot) * Double(height))))
            let pyStart = rawEnd - rawStart >= 5 ? rawStart + 1 : rawStart
            let pyEnd = rawEnd - rawStart >= 5 ? rawEnd - 1 : rawEnd
            let minBgRows = max(3, height / 250)
            guard pyEnd - pyStart + 1 >= minBgRows else { return false }

            let localXLo = (xLo - area.minX) / area.width
            let localXHi = (xHi - area.minX) / area.width
            let pxLo = max(0, min(width - 1, Int(localXLo * Double(width))))
            let pxHi = max(0, min(width - 1, Int(localXHi * Double(width))))
            guard pxHi > pxLo else { return false }

            let sampleCount = 7
            let span = pxHi - pxLo
            let inset = min(4, span / 8)
            let colStart = pxLo + inset
            let colEnd = max(colStart, pxHi - inset)
            let cols: [Int] = (0..<sampleCount).map { i in
                colStart + (colEnd - colStart) * i / max(1, sampleCount - 1)
            }

            if isGreen {
                var consecutiveBgRows = 0
                for py in pyStart...pyEnd {
                    var greenHits = 0
                    for px in cols {
                        let idx = (py * width + px) * 4
                        if Self.isGreenPixel(r: Int(bytes[idx]), g: Int(bytes[idx + 1]), b: Int(bytes[idx + 2])) {
                            greenHits += 1
                        }
                    }
                    if greenHits <= 1 {
                        consecutiveBgRows += 1
                        if consecutiveBgRows >= minBgRows { return true }
                    } else {
                        consecutiveBgRows = 0
                    }
                }
                return false
            }

            // Theme-agnostic peer bubble gap detection matching classifySurface's exact <= 3 canvas band
            // so #FFFFFF (255) cards on #FAFAFA (250, diff=5) are never falsely split line-by-line.
            var consecutiveBgRows = 0
            for py in pyStart...pyEnd {
                var canvasHits = 0
                for px in cols {
                    let idx = (py * width + px) * 4
                    let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                    let luma = (r + g + b) / 3
                    let chroma = max(r, max(g, b)) - min(r, min(g, b))
                    if chroma <= 14 && abs(luma - canvasLuma) <= 3 {
                        canvasHits += 1
                    }
                }
                if canvasHits >= sampleCount - 1 {
                    consecutiveBgRows += 1
                    if consecutiveBgRows >= minBgRows { return true }
                } else {
                    consecutiveBgRows = 0
                }
            }
            return false
        }

        /// Converts a crop pixel rectangle `(boxL, boxR, boxT, boxB)` to Quartz top-left normalized `[0...1]`
        /// coordinates in the full WeChat window.
        public func windowNormalizedRect(boxL: Int, boxR: Int, boxT: Int, boxB: Int) -> CGRect {
            guard width > 0, height > 0 else { return .zero }
            let winX = Double(area.minX) + (Double(boxL) / Double(width)) * Double(area.width)
            let winW = (Double(max(1, boxR - boxL)) / Double(width)) * Double(area.width)
            let winY = (1.0 - Double(area.maxY)) + (Double(boxT) / Double(height)) * Double(area.height)
            let winH = (Double(max(1, boxB - boxT)) / Double(height)) * Double(area.height)
            return CGRect(x: winX, y: winY, width: winW, height: winH)
        }

        /// Computes a 64-bit grayscale difference hash (9x8 box-averaged grid dHash) directly from RGBA bytes
        /// for subpixel-tolerant cross-frame image deduplication in `TimelineStitcher`. Strictly bounds-clamped.
        public func computeDHash(boxL: Int, boxR: Int, boxT: Int, boxB: Int) -> UInt64 {
            guard width > 0, height > 0, bytes.count >= width * height * 4 else { return 0 }
            let clampedL = max(0, min(width - 1, boxL))
            let clampedR = max(clampedL, min(width - 1, boxR))
            let clampedT = max(0, min(height - 1, boxT))
            let clampedB = max(clampedT, min(height - 1, boxB))
            let bw = clampedR - clampedL
            let bh = clampedB - clampedT
            guard bw >= 2, bh >= 2 else { return 0 }

            let insetX = min(bw / 4, max(1, bw / 24))
            let insetY = min(bh / 4, max(1, bh / 24))
            let loX = max(0, min(width - 1, clampedL + insetX))
            let hiX = max(loX, min(width - 1, clampedR - insetX))
            let loY = max(0, min(height - 1, clampedT + insetY))
            let hiY = max(loY, min(height - 1, clampedB - insetY))
            let spanX = max(0, hiX - loX)
            let spanY = max(0, hiY - loY)

            // Small 3x3 cell-neighborhood average smooths 1-2px scroll jitter and preserves diagram contrast.
            let cellRadX = max(0, min(3, spanX / 24))
            let cellRadY = max(0, min(3, spanY / 24))

            @inline(__always)
            func sampleCellLuma(cx: Int, cy: Int) -> Int {
                let x0 = max(loX, cx - cellRadX)
                let x1 = min(hiX, cx + cellRadX)
                let y0 = max(loY, cy - cellRadY)
                let y1 = min(hiY, cy + cellRadY)
                let xs: [Int] = x0 == x1 ? [x0] : [x0, cx, x1]
                let ys: [Int] = y0 == y1 ? [y0] : [y0, cy, y1]
                var sum = 0
                var count = 0
                for py in ys {
                    let rowBase = min(height - 1, max(0, py)) * width
                    for px in xs {
                        let cpx = min(width - 1, max(0, px))
                        let idx = (rowBase + cpx) * 4
                        sum += (Int(bytes[idx]) * 77 + Int(bytes[idx + 1]) * 150 + Int(bytes[idx + 2]) * 29) >> 8
                        count += 1
                    }
                }
                return count > 0 ? (sum / count) : 0
            }

            var hash: UInt64 = 0
            var bit: UInt64 = 0
            for gy in 0..<8 {
                let cy = min(height - 1, loY + (spanY * (gy * 2 + 1)) / 16)
                var prevLuma = 0
                for gx in 0..<9 {
                    let cx = min(width - 1, loX + (spanX * (gx * 2 + 1)) / 18)
                    let luma = sampleCellLuma(cx: cx, cy: cy)
                    if gx > 0 {
                        if luma > prevLuma {
                            hash |= (1 << bit)
                        }
                        bit += 1
                    }
                    prevLuma = luma
                }
            }
            return hash
        }

        /// Detects non-text chat image / photo / screenshot bubbles inside the chat column while strictly
        /// masking out accepted text/card bubbles, time dividers, sender labels, and avatar gutters.
        public func detectMediaRegions(
            occupiedBoxes: [(boxL: Int, boxR: Int, boxT: Int, boxB: Int)],
            excludedYRanges: [(yT: Int, yB: Int)],
            droppedMediaBoxes: [(boxL: Int, boxR: Int, boxT: Int, boxB: Int)]
        ) -> [DetectedMediaRegion] {
            let scale = max(1.0, displayScale)
            let paneWidthPt = Double(width) / scale
            guard width >= 160, height >= 80, paneWidthPt >= 220 else { return [] }

            // Real WeChat peer/self avatars sit at ~20..54pt from pane edges; start at 56pt so avatar edges
            // never bleed into cropped photos or distort dHash.
            let avatarEdgePx = Int((56.0 * scale).rounded())
            let scanL = max(0, avatarEdgePx)
            let scanR = min(width - 1, width - 1 - avatarEdgePx)
            guard scanR - scanL >= Int((60.0 * scale).rounded()) else { return [] }

            let yPad = max(2, Int((2.5 * scale).rounded()))
            var rowMasked = [Bool](repeating: false, count: height)
            for box in occupiedBoxes {
                let lo = max(0, box.boxT - yPad)
                let hi = min(height - 1, box.boxB + yPad)
                if lo <= hi {
                    for y in lo...hi { rowMasked[y] = true }
                }
            }
            for rng in excludedYRanges {
                let lo = max(0, rng.yT - yPad)
                let hi = min(height - 1, rng.yB + yPad)
                if lo <= hi {
                    for y in lo...hi {
                        // Do not bisect a filtered WeChat-in-WeChat screenshot if an inner system notice
                        // (e.g. "加入了群聊") happened to register in `excludedYRanges`.
                        let insideDroppedMedia = droppedMediaBoxes.contains { d in
                            y >= d.boxT && y <= d.boxB
                        }
                        if !insideDroppedMedia {
                            rowMasked[y] = true
                        }
                    }
                }
            }

            @inline(__always)
            func isCanvas(_ x: Int, _ y: Int) -> Bool {
                let idx = (y * width + x) * 4
                let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                let luma = (r + g + b) / 3
                return chroma <= 14 && abs(luma - canvasLuma) <= 4
            }

            let stepY = scale < 1.5 ? 2 : 4
            let stepX = scale < 1.5 ? 2 : 4
            let minSpanPx = Int((34.0 * scale).rounded())
            let maxBridgeGapPx = Int((7.0 * scale).rounded())
            let horizSplitGapPx = max(stepX * 2, Int((8.0 * scale).rounded()))

            struct RawSpan {
                var minX: Int
                var maxX: Int
                var minY: Int
                var maxY: Int
            }
            var spans: [RawSpan] = []

            for y in stride(from: 0, to: height, by: stepY) {
                if rowMasked[y] { continue }
                // Split disconnected horizontal non-canvas runs separated by a >= 8pt canvas gap so
                // unrelated edge artifacts never fuse horizontally into a photo bubble.
                var rowSegments: [(minX: Int, maxX: Int, hits: Int)] = []
                var segMinX = -1
                var segMaxX = -1
                var segHits = 0
                var canvasGapPx = 0

                for x in stride(from: scanL, through: scanR, by: stepX) {
                    if !isCanvas(x, y) {
                        if segMinX < 0 {
                            segMinX = x
                            segMaxX = x
                            segHits = 1
                            canvasGapPx = 0
                        } else if canvasGapPx >= horizSplitGapPx {
                            if segHits >= 4 && (segMaxX - segMinX) >= minSpanPx {
                                rowSegments.append((segMinX, segMaxX, segHits))
                            }
                            segMinX = x
                            segMaxX = x
                            segHits = 1
                            canvasGapPx = 0
                        } else {
                            segMaxX = x
                            segHits += 1
                            canvasGapPx = 0
                        }
                    } else if segMinX >= 0 {
                        canvasGapPx += stepX
                    }
                }
                if segMinX >= 0 && segHits >= 4 && (segMaxX - segMinX) >= minSpanPx {
                    rowSegments.append((segMinX, segMaxX, segHits))
                }

                for seg in rowSegments {
                    var mergedIdx: Int? = nil
                    for idx in stride(from: spans.count - 1, through: 0, by: -1) {
                        let s = spans[idx]
                        if (y - s.maxY) > maxBridgeGapPx { continue }
                        let ovL = max(s.minX, seg.minX)
                        let ovR = min(s.maxX, seg.maxX)
                        let minW = max(1, min(s.maxX - s.minX, seg.maxX - seg.minX))
                        if ovR > ovL && (ovR - ovL) * 100 >= minW * 30 {
                            mergedIdx = idx
                            break
                        }
                    }
                    if let idx = mergedIdx {
                        spans[idx].minX = min(spans[idx].minX, seg.minX)
                        spans[idx].maxX = max(spans[idx].maxX, seg.maxX)
                        spans[idx].maxY = y
                    } else {
                        spans.append(RawSpan(minX: seg.minX, maxX: seg.maxX, minY: y, maxY: y))
                    }
                }
            }

            var regions: [DetectedMediaRegion] = []
            for raw in spans {
                var boxL = max(scanL, raw.minX - stepX)
                var boxR = min(scanR, raw.maxX + stepX)
                var boxT = max(0, raw.minY - stepY)
                var boxB = min(height - 1, raw.maxY + stepY)

                while boxT < boxB {
                    var hit = false
                    let sx = max(1, (boxR - boxL) / 16)
                    for x in stride(from: boxL, through: boxR, by: sx) {
                        if !isCanvas(x, boxT) { hit = true; break }
                    }
                    if hit { break }
                    boxT += 1
                }
                while boxB > boxT {
                    var hit = false
                    let sx = max(1, (boxR - boxL) / 16)
                    for x in stride(from: boxL, through: boxR, by: sx) {
                        if !isCanvas(x, boxB) { hit = true; break }
                    }
                    if hit { break }
                    boxB -= 1
                }
                while boxL < boxR {
                    var hit = false
                    let sy = max(1, (boxB - boxT) / 16)
                    for y in stride(from: boxT, through: boxB, by: sy) {
                        if !isCanvas(boxL, y) { hit = true; break }
                    }
                    if hit { break }
                    boxL += 1
                }
                while boxR > boxL {
                    var hit = false
                    let sy = max(1, (boxB - boxT) / 16)
                    for y in stride(from: boxT, through: boxB, by: sy) {
                        if !isCanvas(boxR, y) { hit = true; break }
                    }
                    if hit { break }
                    boxR -= 1
                }

                let isTopClipped = (boxT <= 4)
                let isBotClipped = (boxB >= height - 5)
                let widthPt = Double(boxR - boxL) / scale
                let heightPt = Double(boxB - boxT) / scale
                let minH = (isTopClipped || isBotClipped) ? 40.0 : 48.0
                guard widthPt >= 48.0, heightPt >= minH, widthPt <= paneWidthPt - 88.0 else { continue }

                let boxLeftPt = Double(boxL) / scale
                let boxRightInsetPt = Double(width - 1 - boxR) / scale
                let hasLeftPeerAnchor = (boxLeftPt >= 46.0 && boxLeftPt <= 108.0)
                let hasRightSelfAnchor = (boxRightInsetPt >= 46.0 && boxRightInsetPt <= 108.0)
                let side: BubbleSide
                if hasLeftPeerAnchor && !hasRightSelfAnchor {
                    side = .peer
                } else if hasRightSelfAnchor && !hasLeftPeerAnchor {
                    side = .selfUser
                } else if hasLeftPeerAnchor && hasRightSelfAnchor {
                    side = (boxLeftPt <= boxRightInsetPt + 12.0) ? .peer : .selfUser
                } else {
                    continue
                }

                let areaBox = max(1, (boxR - boxL) * (boxB - boxT))
                let overlapsAccepted = occupiedBoxes.contains { occ in
                    let ovW = max(0, min(boxR, occ.boxR) - max(boxL, occ.boxL))
                    let ovH = max(0, min(boxB, occ.boxB) - max(boxT, occ.boxT))
                    return (ovW * ovH) * 100 >= areaBox * 25
                }
                if overlapsAccepted { continue }

                let overlapsDroppedScreenshot = droppedMediaBoxes.contains { d in
                    let ovW = max(0, min(boxR, d.boxR) - max(boxL, d.boxL))
                    let ovH = max(0, min(boxB, d.boxB) - max(boxT, d.boxT))
                    return ovW > 0 && ovH > 0
                }

                var nonCanvasCount = 0
                var greenCount = 0
                var maxChroma = 0
                var minLuma = 255
                var maxLuma = 0
                var totalSamples = 0
                for gy in 1...8 {
                    let py = boxT + ((boxB - boxT) * gy) / 9
                    for gx in 1...8 {
                        let px = boxL + ((boxR - boxL) * gx) / 9
                        let idx = (py * width + px) * 4
                        let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                        let chroma = max(r, max(g, b)) - min(r, min(g, b))
                        let luma = (r + g + b) / 3
                        totalSamples += 1
                        if !(chroma <= 14 && abs(luma - canvasLuma) <= 4) {
                            nonCanvasCount += 1
                        }
                        if Self.isGreenPixel(r: r, g: g, b: b) {
                            greenCount += 1
                        }
                        if chroma > maxChroma { maxChroma = chroma }
                        if luma < minLuma { minLuma = luma }
                        if luma > maxLuma { maxLuma = luma }
                    }
                }
                guard totalSamples > 0, nonCanvasCount * 100 >= totalSamples * 22 else { continue }
                let lumaSpread = maxLuma - minLuma
                if greenCount * 100 >= totalSamples * 85 && lumaSpread < 20 { continue }
                guard overlapsDroppedScreenshot || maxChroma >= 12 || lumaSpread >= 24 else { continue }

                // Skip clipped monochrome peer text-bubble slivers whose half-sliced glyphs were dropped
                // or unreadable by Vision, while still cropping colorful photos/charts and filtered screenshots.
                if !overlapsDroppedScreenshot && maxChroma < 16 && (isTopClipped || isBotClipped) {
                    let pInsetX = min(Int((3.0 * scale).rounded()), max(1, (boxR - boxL) / 12))
                    let pInsetY = min(Int((3.0 * scale).rounded()), max(1, (boxB - boxT) / 12))
                    let pL = min(boxR, boxL + pInsetX)
                    let pR = max(pL, boxR - pInsetX)
                    let pT = min(boxB, boxT + pInsetY)
                    let pB = max(pT, boxB - pInsetY)

                    @inline(__always)
                    func isPeerPerim(_ px: Int, _ py: Int) -> Bool {
                        let idx = (py * width + px) * 4
                        let r = Int(bytes[idx]), g = Int(bytes[idx + 1]), b = Int(bytes[idx + 2])
                        let luma = (r + g + b) / 3
                        let chroma = max(r, max(g, b)) - min(r, min(g, b))
                        return isPeerBubbleLuma(luma, chroma: chroma)
                    }

                    var perimPeerHits = 0
                    var perimTotal = 0
                    for k in 1...7 {
                        let xk = pL + ((pR - pL) * k) / 8
                        let yk = pT + ((pB - pT) * k) / 8
                        if !isTopClipped {
                            if isPeerPerim(xk, pT) { perimPeerHits += 1 }
                            perimTotal += 1
                        }
                        if !isBotClipped {
                            if isPeerPerim(xk, pB) { perimPeerHits += 1 }
                            perimTotal += 1
                        }
                        if isPeerPerim(pL, yk) { perimPeerHits += 1 }
                        if isPeerPerim(pR, yk) { perimPeerHits += 1 }
                        perimTotal += 2
                    }
                    if perimTotal > 0 && perimPeerHits * 100 >= perimTotal * 75 {
                        continue
                    }
                }

                let dHash = computeDHash(boxL: boxL, boxR: boxR, boxT: boxT, boxB: boxB)
                let winRect = windowNormalizedRect(boxL: boxL, boxR: boxR, boxT: boxT, boxB: boxB)
                let visionYTop = Double(area.minY) + (1.0 - Double(boxT) / Double(height)) * Double(area.height)
                let visionYBottom = Double(area.minY) + (1.0 - Double(boxB) / Double(height)) * Double(area.height)
                regions.append(DetectedMediaRegion(
                    boxL: boxL,
                    boxR: boxR,
                    boxT: boxT,
                    boxB: boxB,
                    side: side,
                    isTopClipped: isTopClipped,
                    isBottomClipped: isBotClipped,
                    dHash: dHash,
                    windowNormalizedRect: winRect,
                    visionYTop: visionYTop,
                    visionYBottom: visionYBottom
                ))
            }

            regions.sort { $0.boxT < $1.boxT }
            return regions
        }
    }

    public init() {}

    /// Captures a single in-memory frame of the target WeChat window using ScreenCaptureKit.
    public func captureWindowImage(windowID: CGWindowID) async throws -> (image: CGImage, windowFrame: CGRect, windowTitle: String)? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let win = content.windows.first(where: { $0.windowID == windowID }),
              win.windowLayer == 0, win.isOnScreen,
              win.frame.width >= 320, win.frame.height >= 320 else {
            return nil
        }

        let filter = SCContentFilter(desktopIndependentWindow: win)
        let cfg = SCStreamConfiguration()
        cfg.width = max(1, Int(win.frame.width) * 2)
        cfg.height = max(1, Int(win.frame.height) * 2)
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        let title = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (image, win.frame, title)
    }

    /// Captures any on-screen window (including borderless Qt/native context-menu popups at `windowLayer > 0`)
    /// strictly in memory for Plan B visual menu-item localization.
    public func captureAnyWindowImage(windowID: CGWindowID) async throws -> (image: CGImage, windowFrame: CGRect)? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let win = content.windows.first(where: { $0.windowID == windowID }),
              win.isOnScreen,
              win.frame.width >= 40, win.frame.height >= 28 else {
            return nil
        }
        let filter = SCContentFilter(desktopIndependentWindow: win)
        let cfg = SCStreamConfiguration()
        cfg.width = max(1, Int(win.frame.width) * 2)
        cfg.height = max(1, Int(win.frame.height) * 2)
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        return (image, win.frame)
    }

    /// Computes geometry + pixel hash for fast unchanged-frame detection without running Vision OCR.
    public func inspectGeometryAndHash(
        cgImage: CGImage,
        windowFrameWidth: CGFloat,
        windowFrameHeight: CGFloat? = nil,
        windowTitle: String
    ) -> (paneLeft: Double, paneRight: Double, headerBottom: Double, inputFloor: Double, frameHash: String) {
        let genericTitle = windowTitle.isEmpty || windowTitle == "微信" || windowTitle.lowercased() == "wechat"
        let paneLeft = detectPaneLeft(
            cgImage: cgImage,
            hasSidebar: genericTitle || windowFrameWidth >= 680,
            fallbackToNoSidebar: !genericTitle,
            logicalWidthHint: Double(windowFrameWidth)
        )
        let paneRight = detectPaneRight(
            cgImage: cgImage,
            paneLeft: paneLeft,
            logicalWidthHint: Double(windowFrameWidth)
        )
        let headerBottom = detectHeaderBottom(
            cgImage: cgImage,
            paneLeft: paneLeft,
            paneRight: paneRight,
            logicalHeightHint: windowFrameHeight.map(Double.init)
        )
        let floor = inputBoundary(cgImage: cgImage, paneLeft: paneLeft, paneRight: paneRight)
        let hash = computeFrameHash(cgImage: cgImage, paneLeft: paneLeft, paneRight: paneRight, heightRatio: 1.0 - floor)
        return (paneLeft, paneRight, headerBottom, floor, hash)
    }

    /// Runs Vision OCR on an in-memory CGImage and extracts structured chat bubbles with time dividers.
    /// When `captureMediaRoot` is non-nil (explicit user-initiated copy only), detected image/screenshot bubbles
    /// are cropped into `<captureMediaRoot>/attachments/` (`0o700`/`0o600`, SHA-256 deduped) and interleaved
    /// chronologically with text and link-card bubbles.
    public func recognizeFrame(
        cgImage: CGImage,
        paneLeft: Double,
        paneRight: Double? = nil,
        headerBottom: Double? = nil,
        inputFloor: Double,
        frameHash: String,
        windowTitleHint: String? = nil,
        fallbackSessionTitle: String? = nil,
        windowFrameSize: CGSize? = nil,
        captureMediaRoot: URL? = nil
    ) throws -> RecognizedChatFrame? {
        let resolvedPaneRight = paneRight ?? detectPaneRight(
            cgImage: cgImage,
            paneLeft: paneLeft,
            logicalWidthHint: windowFrameSize.map { Double($0.width) }
        )
        let resolvedHeaderBottom = headerBottom ?? detectHeaderBottom(
            cgImage: cgImage,
            paneLeft: paneLeft,
            paneRight: resolvedPaneRight,
            logicalHeightHint: windowFrameSize.map { Double($0.height) }
        )
        let headerResult: HeaderTitleResult
        let primaryHeader = try detectHeaderTitleResult(
            cgImage: cgImage,
            paneLeft: paneLeft,
            paneRight: resolvedPaneRight,
            headerBottom: resolvedHeaderBottom
        )
        if case .empty = primaryHeader, paneLeft >= 0.08, paneLeft + 0.008 < resolvedPaneRight - 0.15 {
            // If `detectPaneLeft` landed a few pixels inside the sidebar border, step ~8-10pt right
            // past any residual dark sidebar hairline and retry header OCR once.
            headerResult = try detectHeaderTitleResult(
                cgImage: cgImage,
                paneLeft: paneLeft + 0.008,
                paneRight: resolvedPaneRight,
                headerBottom: resolvedHeaderBottom
            )
        } else {
            headerResult = primaryHeader
        }
        // If OCR explicitly detected a non-chat page header (e.g. "服务通知", "订阅号消息", "微信支付", "朋友圈"),
        // abort immediately instead of falling back to an untitled placeholder!
        if case .rejectedNonChat = headerResult {
            return nil
        }
        let rawHeader: String?
        if case .found(let h) = headerResult {
            rawHeader = h
        } else {
            rawHeader = nil
        }

        let usedFallback: Bool
        let titleCandidate: String?
        if let rawHeader {
            titleCandidate = rawHeader
            usedFallback = false
        } else if let hint = windowTitleHint,
                  !Self.isExplicitNonChatHeader(hint),
                  TextSanitizer.isPlausibleChatTitle(TextSanitizer.singleLine(TextSanitizer.sanitize(hint, as: .ocrTitle)), fromOCR: false)
        {
            titleCandidate = hint
            usedFallback = false
        } else if let fallbackSessionTitle {
            titleCandidate = fallbackSessionTitle
            usedFallback = true
        } else {
            return nil
        }
        guard let selectedRaw = titleCandidate else { return nil }
        let sanitizedRaw = TextSanitizer.singleLine(TextSanitizer.sanitize(selectedRaw, as: .ocrTitle))
        if !usedFallback && Self.isExplicitNonChatHeader(sanitizedRaw) {
            return nil
        }
        let displayTitle = TextSanitizer.displayTitle(sanitizedRaw)
        guard !displayTitle.isEmpty,
              usedFallback || TextSanitizer.isPlausibleChatTitle(sanitizedRaw, fromOCR: rawHeader != nil) else {
            return nil
        }
        // Strip icon artifacts before matching "(N)" so a trailing muted-bell dot never hides group membership;
        // require N >= 2 so 1-person self-note groups like "todo (1)" never fabricate "群成员:" sender labels.
        let isGroup = usedFallback ? false : (Self.groupMemberCount(from: sanitizedRaw).map { $0 >= 2 } ?? false)

        let chatTopY = max(inputFloor + 0.15, min(0.955, 1.0 - resolvedHeaderBottom - 0.002))
        let areaWidth = max(0.15, resolvedPaneRight - paneLeft)
        let area = CGRect(x: paneLeft, y: inputFloor, width: areaWidth, height: chatTopY - inputFloor)
        let resolvedScale: Double?
        if let sz = windowFrameSize, sz.height > 100 {
            resolvedScale = max(1.0, Double(cgImage.height) / Double(sz.height))
        } else {
            resolvedScale = nil
        }
        let (obs, rgba) = try runVisionOCRWithBuffer(on: cgImage, probeGreen: true, region: area, displayScale: resolvedScale)
        let diag = buildBubblesWithDiagnostics(
            observations: obs,
            paneLeft: paneLeft,
            paneRight: resolvedPaneRight,
            inputFloor: inputFloor,
            chatTopY: chatTopY,
            isGroup: isGroup,
            rgba: rgba,
            logicalWindowSize: windowFrameSize,
            detectMediaRegions: captureMediaRoot != nil
        )

        let effectiveIsGroup = isGroup || diag.inferredIsGroup
        var combined = diag.positionedBubbles
        var newlyCreatedMediaPaths = Set<String>()
        if let mediaRoot = captureMediaRoot, !diag.mediaItems.isEmpty {
            let imgW = CGFloat(cgImage.width)
            let imgH = CGFloat(cgImage.height)
            for item in diag.mediaItems {
                let r = item.region.windowNormalizedRect
                let cropX = max(0, min(imgW - 1, (r.minX * imgW).rounded(.down)))
                let cropY = max(0, min(imgH - 1, (r.minY * imgH).rounded(.down)))
                let cropW = max(1, min(imgW - cropX, (r.width * imgW).rounded(.up)))
                let cropH = max(1, min(imgH - cropY, (r.height * imgH).rounded(.up)))
                guard let cropped = cgImage.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH)),
                      let pngData = MediaAttachmentStore.encodePNG(cgImage: cropped),
                      let saved = MediaAttachmentStore.savePrivateImageDetailed(
                          data: pngData,
                          prefix: "img",
                          fileExtension: "png",
                          rootDir: mediaRoot
                      )
                else { continue }

                if saved.createdNew {
                    newlyCreatedMediaPaths.insert(saved.url.path)
                }
                let bubble = CapturedBubble(
                    side: item.region.side,
                    senderLabel: effectiveIsGroup ? item.senderLabel : nil,
                    text: MediaAttachmentStore.formatImageBubbleText(fileURL: saved.url),
                    timeLabel: item.timeLabel,
                    isGreen: false,
                    isTopClipped: item.region.isTopClipped,
                    isBottomClipped: item.region.isBottomClipped,
                    kind: .image,
                    sharedURL: nil,
                    mediaPath: saved.url.path,
                    mediaHash: item.region.dHash,
                    isOriginalMedia: false,
                    windowNormalizedRect: item.region.windowNormalizedRect
                )
                combined.append((sortY: Double(r.minY), bubble: bubble))
            }
            combined.sort { $0.sortY < $1.sortY }
        }

        let bubbles = combined.map(\.bubble)
        guard !bubbles.isEmpty else { return nil }

        return RecognizedChatFrame(
            title: displayTitle,
            isGroup: effectiveIsGroup,
            bubbles: bubbles,
            paneLeft: paneLeft,
            paneRight: resolvedPaneRight,
            inputFloor: inputFloor,
            frameHash: frameHash,
            usedFallbackTitle: usedFallback,
            skippedMediaCount: diag.skippedMediaCount,
            newlyCreatedMediaPaths: newlyCreatedMediaPaths
        )
    }

    private static func groupMemberCount(from rawTitle: String) -> Int? {
        let cleaned = TextSanitizer.stripIconArtifacts(rawTitle)
        guard let regex = try? NSRegularExpression(pattern: #"[（(](\d+)[）)]$"#) else { return nil }
        let ns = cleaned as NSString
        guard let m = regex.firstMatch(in: cleaned, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 2 else { return nil }
        return Int(ns.substring(with: m.range(at: 1)))
    }

    // MARK: - Layout Detection

    private func estimatePaneLeft(width: Int, hasSidebar: Bool, logicalWidthHint: Double? = nil) -> Double {
        guard hasSidebar else { return 0.02 }
        let logicalW = logicalWidthHint ?? (width >= 1500 ? Double(width) / 2.0 : Double(width))
        let minRatio = min(0.22, max(0.08, 240.0 / max(1.0, logicalW)))
        return min(0.38, max(minRatio, 325.0 / max(1.0, logicalW)))
    }

    public func detectPaneLeft(
        cgImage: CGImage,
        hasSidebar: Bool,
        fallbackToNoSidebar: Bool = false,
        logicalWidthHint: Double? = nil
    ) -> Double {
        let fallback = fallbackToNoSidebar
            ? 0.02
            : estimatePaneLeft(width: cgImage.width, hasSidebar: hasSidebar, logicalWidthHint: logicalWidthHint)
        guard hasSidebar, cgImage.width >= 600, cgImage.height >= 400 else { return fallback }
        let sampleW = 640
        let sampleH = 120
        var gray = [UInt8](repeating: 0, count: sampleW * sampleH)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &gray, width: sampleW, height: sampleH, bitsPerComponent: 8,
            bytesPerRow: sampleW, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return fallback }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        // Scale minimum scan ratio by logical width so ultra-wide windows (e.g. 2000pt with 300pt sidebar = 0.15)
        // never miss the true sidebar divider or slice off the header title & left peer bubbles.
        let logicalW = logicalWidthHint ?? (cgImage.width >= 1500 ? Double(cgImage.width) / 2.0 : Double(cgImage.width))
        let minRatio = min(0.18, max(0.08, 180.0 / max(1.0, logicalW)))
        let xMin = Int(Double(sampleW) * minRatio)
        let xMax = Int(Double(sampleW) * 0.45)
        let yStart = Int(Double(sampleH) * 0.14)
        let yEnd = Int(Double(sampleH) * 0.80)
        let rowCount = max(1, yEnd - yStart)

        var bestX = -1
        var bestScore = 0.0
        for x in xMin...xMax {
            var edgeHits = 0
            var lumSum = 0
            var lumSqSum = 0
            for y in yStart..<yEnd {
                let c = Int(gray[y * sampleW + x])
                let l = Int(gray[y * sampleW + max(0, x - 3)])
                let r = Int(gray[y * sampleW + min(sampleW - 1, x + 3)])
                if abs(c - l) >= 5 || abs(c - r) >= 5 || abs(l - r) >= 6 {
                    edgeHits += 1
                }
                lumSum += c
                lumSqSum += c * c
            }
            let edgeRatio = Double(edgeHits) / Double(rowCount)
            if edgeRatio < 0.72 { continue }
            let mean = Double(lumSum) / Double(rowCount)
            let variance = max(0.0, Double(lumSqSum) / Double(rowCount) - mean * mean)
            if variance <= 90.0 {
                let score = edgeRatio * 100.0 - variance * 0.25
                if score > bestScore {
                    bestScore = score
                    bestX = x
                }
            }
        }
        guard bestX > 0 else {
            // Standalone popout chat windows sometimes report an empty or generic CGWindowName ("微信"/"")
            // despite having no sidebar. When no vertical divider exists and the far-left edge matches the
            // far-right chat canvas background uniformly, treat the window as sidebar-free (`0.02`).
            if !fallbackToNoSidebar {
                var leftStrip: [Int] = []
                var rightStrip: [Int] = []
                for y in stride(from: Int(Double(sampleH) * 0.12), to: Int(Double(sampleH) * 0.85), by: 2) {
                    for x in 2...12 { leftStrip.append(Int(gray[y * sampleW + x])) }
                    for x in (sampleW - 14)...(sampleW - 4) { rightStrip.append(Int(gray[y * sampleW + x])) }
                }
                leftStrip.sort()
                rightStrip.sort()
                if !leftStrip.isEmpty && !rightStrip.isEmpty {
                    let lMed = leftStrip[leftStrip.count / 2]
                    let rMed = rightStrip[rightStrip.count / 2]
                    let lIQR = leftStrip[(leftStrip.count * 3) / 4] - leftStrip[leftStrip.count / 4]
                    if abs(lMed - rMed) <= 4 && lIQR <= 4 {
                        return 0.02
                    }
                }
            }
            return fallback
        }
        // Keep a tiny +0.0015 clearance past the 1px vertical hairline so the header title (which starts
        // ~16pt right of the border in macOS WeChat 4.2.1) never gets its first character sliced off.
        return min(0.45, max(minRatio, Double(bestX) / Double(sampleW) + 0.0015))
    }

    /// Detects an open right-side "聊天信息" drawer (~220-340pt right panel) spanning header + chat + input
    /// so its background cannot hijack `canvasLuma`, break horizontal hairlines, or leak drawer UI strings.
    public func detectPaneRight(
        cgImage: CGImage,
        paneLeft: Double,
        logicalWidthHint: Double? = nil
    ) -> Double {
        let logicalW = logicalWidthHint ?? (cgImage.width >= 1500 ? Double(cgImage.width) / 2.0 : Double(cgImage.width))
        guard (1.0 - paneLeft) * logicalW >= 480, cgImage.width >= 600, cgImage.height >= 400 else {
            return 1.0
        }
        let sampleW = 640
        let sampleH = 120
        var gray = [UInt8](repeating: 0, count: sampleW * sampleH)
        guard let ctx = CGContext(
            data: &gray, width: sampleW, height: sampleH, bitsPerComponent: 8,
            bytesPerRow: sampleW, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return 1.0 }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        let minRatio = max(paneLeft + 0.28, 1.0 - min(0.45, 380.0 / max(1.0, logicalW)))
        let maxRatio = min(0.92, 1.0 - max(0.08, 180.0 / max(1.0, logicalW)))
        guard minRatio < maxRatio else { return 1.0 }

        let xMin = Int(Double(sampleW) * minRatio)
        let xMax = Int(Double(sampleW) * maxRatio)
        // Require a full-height vertical divider spanning header, chat, AND input zones (0.04..0.96);
        // chat bubbles/cards/screenshots stop at header/input hairlines and never span >82% of window height.
        let yStart = Int(Double(sampleH) * 0.04)
        let yEnd = Int(Double(sampleH) * 0.96)
        let rowCount = max(1, yEnd - yStart)

        var bestX = -1
        var bestScore = 0.0
        for x in xMin...xMax {
            var edgeHits = 0
            var lumSum = 0
            var lumSqSum = 0
            for y in yStart..<yEnd {
                let c = Int(gray[y * sampleW + x])
                let l = Int(gray[y * sampleW + max(0, x - 3)])
                let r = Int(gray[y * sampleW + min(sampleW - 1, x + 3)])
                if abs(c - l) >= 4 || abs(c - r) >= 4 || abs(l - r) >= 4 {
                    edgeHits += 1
                }
                lumSum += c
                lumSqSum += c * c
            }
            let edgeRatio = Double(edgeHits) / Double(rowCount)
            if edgeRatio < 0.82 { continue }
            let mean = Double(lumSum) / Double(rowCount)
            let variance = max(0.0, Double(lumSqSum) / Double(rowCount) - mean * mean)
            if variance <= 80.0 {
                // Verify distinct background or continuous border separating chat canvas on left from drawer on right
                var leftBG: [Int] = []
                var rightBG: [Int] = []
                for y in stride(from: yStart, to: yEnd, by: 3) {
                    leftBG.append(Int(gray[y * sampleW + max(0, x - 8)]))
                    rightBG.append(Int(gray[y * sampleW + min(sampleW - 1, x + 8)]))
                }
                leftBG.sort()
                rightBG.sort()
                let bgDiff = abs(leftBG[leftBG.count / 2] - rightBG[rightBG.count / 2])
                if bgDiff >= 3 || edgeRatio >= 0.92 {
                    let score = edgeRatio * 100.0 + Double(min(bgDiff, 20)) - variance * 0.25
                    if score > bestScore {
                        bestScore = score
                        bestX = x
                    }
                }
            }
        }
        guard bestX > 0 else { return 1.0 }
        return max(paneLeft + 0.25, min(0.95, Double(bestX) / Double(sampleW) - 0.002))
    }

    /// Detects a uniform full-width horizontal divider hairline across the chat pane at full vertical pixel sharpness.
    /// Requires the candidate row itself to be the hairline (or a sharp 1px step edge) rather than triggering
    /// `stepY` rows early on the flat canvas beside it.
    private func findHorizontalHairline(
        cgImage: CGImage,
        paneLeft: Double,
        paneRight: Double = 1.0,
        yTopMin: Double,
        yTopMax: Double,
        bottomUp: Bool
    ) -> Double? {
        let clampedRight = max(paneLeft + 0.15, min(1.0, paneRight))
        let paneSpan = clampedRight - paneLeft
        let srcX = Int(Double(cgImage.width) * min(0.95, paneLeft + min(0.03, paneSpan * 0.06)))
        let srcEndX = Int(Double(cgImage.width) * max(paneLeft + 0.10, clampedRight - min(0.03, paneSpan * 0.06)))
        let srcW = srcEndX - srcX
        let srcH = cgImage.height
        guard srcW >= 80, srcH >= 200,
              let strip = cgImage.cropping(to: CGRect(x: srcX, y: 0, width: srcW, height: srcH)) else {
            return nil
        }

        let sampleW = 128
        let sampleH = min(4096, srcH)
        var gray = [UInt8](repeating: 0, count: sampleW * sampleH)
        guard let ctx = CGContext(
            data: &gray, width: sampleW, height: sampleH, bitsPerComponent: 8,
            bytesPerRow: sampleW, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = sampleH == srcH ? .none : .medium
        ctx.draw(strip, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        let stepY = max(2, min(5, sampleH / 450))
        let lo = max(stepY, Int(Double(sampleH) * yTopMin))
        let hi = min(sampleH - 1 - stepY, Int(Double(sampleH) * yTopMax))
        guard lo <= hi else { return nil }

        let colLo = 2
        let colHi = sampleW - 2
        let colCount = colHi - colLo
        var rowBuf = [Int](repeating: 0, count: colCount)

        let rows: [Int] = bottomUp ? Array(stride(from: hi, through: lo, by: -1)) : Array(lo...hi)
        for row in rows {
            let base = row * sampleW
            for i in 0..<colCount {
                rowBuf[i] = Int(gray[base + colLo + i])
            }
            let sorted = rowBuf.sorted()
            let med = sorted[colCount / 2]

            var sameAsRow = 0
            var bothSideHairline = 0
            var sharpStepEdge = 0
            var outerLeftHairline = 0
            var outerRightHairline = 0
            var outerSharp1Px = 0
            let prevBase = (row - 1) * sampleW
            let nextBase = (row + 1) * sampleW
            let aboveBase = (row - stepY) * sampleW
            let belowBase = (row + stepY) * sampleW
            for i in 0..<colCount {
                let c = colLo + i
                let here = Int(gray[base + c])
                if abs(here - med) <= 3 { sameAsRow += 1 }
                let prev1 = Int(gray[prevBase + c])
                let next1 = Int(gray[nextBase + c])
                let above = Int(gray[aboveBase + c])
                let below = Int(gray[belowBase + c])
                let isBoth = abs(here - above) >= 4 && abs(here - below) >= 4
                if isBoth {
                    bothSideHairline += 1
                    if i < 6 { outerLeftHairline += 1 }
                    if i >= colCount - 6 { outerRightHairline += 1 }
                    if (i < 6 || i >= colCount - 6) && (abs(here - prev1) >= 4 || abs(here - next1) >= 4) {
                        outerSharp1Px += 1
                    }
                } else if abs(here - prev1) >= 4 && abs(above - below) >= 5 {
                    sharpStepEdge += 1
                }
            }
            let edgeHits = bothSideHairline + sharpStepEdge
            // Fallback for dark-mode hairlines partially masked by a bottom-clipped dark bubble/screenshot:
            // require BOTH outer avatar gutters (where no bubble can sit) to be sharp 1-2px hairlines,
            // preventing any 4pt flat canvas gap between a wide bubble and quote chip from false-triggering!
            let isMaskedOuterHairline = sameAsRow * 100 >= colCount * 96
                && bothSideHairline * 100 >= colCount * 58
                && outerLeftHairline >= 4 && outerRightHairline >= 4 && outerSharp1Px >= 6
            if (sameAsRow * 100 >= colCount * 92 && edgeHits * 100 >= colCount * 86) || isMaskedOuterHairline {
                return Double(row) / Double(sampleH)
            }
        }
        return nil
    }

    /// Detects the top-down ratio of the WeChat chat header divider (e.g. ~0.071 / 67pt on macOS WeChat 4.2.1).
    public func detectHeaderBottom(
        cgImage: CGImage,
        paneLeft: Double,
        paneRight: Double = 1.0,
        logicalHeightHint: Double? = nil
    ) -> Double {
        if let ratio = findHorizontalHairline(
            cgImage: cgImage,
            paneLeft: paneLeft,
            paneRight: paneRight,
            yTopMin: 0.04,
            yTopMax: 0.175,
            bottomUp: false
        ) {
            return min(0.18, max(0.04, ratio))
        }
        let logicalH = logicalHeightHint ?? (cgImage.height >= 1200 ? Double(cgImage.height) / 2.0 : Double(cgImage.height))
        return min(0.16, max(0.055, 68.0 / max(1.0, logicalH)))
    }

    public func inputBoundary(cgImage: CGImage, paneLeft: Double, paneRight: Double = 1.0) -> Double {
        let fallback = 0.20
        // Scan top-down across 48%..90% (handles compact 460pt windows with a 200pt input box) so the true
        // chat/input divider wins over any secondary divider (such as a quoted-reply bar) lower inside the input box.
        if let topRatio = findHorizontalHairline(
            cgImage: cgImage,
            paneLeft: paneLeft,
            paneRight: paneRight,
            yTopMin: 0.48,
            yTopMax: 0.90,
            bottomUp: false
        ) {
            return min(0.54, max(0.10, 1.0 - topRatio + 0.003))
        }
        return fallback
    }

    public func computeFrameHash(cgImage: CGImage, paneLeft: Double, paneRight: Double = 1.0, heightRatio: Double = 0.80) -> String {
        let x = Int(Double(cgImage.width) * paneLeft)
        let xEnd = min(cgImage.width, Int(Double(cgImage.width) * max(paneLeft + 0.10, min(1.0, paneRight))))
        let w = xEnd - x
        let h = Int(Double(cgImage.height) * heightRatio)
        guard w > 0, h > 0, w <= 16384, h <= 16384,
              let target = cgImage.cropping(to: CGRect(x: x, y: 0, width: w, height: h)),
              let ctx = CGContext(
                  data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
              ),
              let bytes = ctx.data else {
            return ""
        }
        ctx.draw(target, in: CGRect(x: 0, y: 0, width: w, height: h))
        let digest = withExtendedLifetime(ctx) {
            SHA256.hash(data: UnsafeRawBufferPointer(start: bytes, count: w * h))
        }
        return "\(x):\(w):\(h):" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Vision OCR & Bubble Assembly

    private func runVisionOCRWithBuffer(
        on cgImage: CGImage,
        probeGreen: Bool,
        region: CGRect? = nil,
        displayScale: Double? = nil
    ) throws -> ([ObsItem], RGBABuffer?) {
        let source: CGImage
        let area: CGRect
        if let region {
            let w = CGFloat(cgImage.width)
            let h = CGFloat(cgImage.height)
            let rect = CGRect(
                x: ceil(region.minX * w),
                y: ceil((1.0 - region.maxY) * h),
                width: floor(region.maxX * w) - ceil(region.minX * w),
                height: floor((1.0 - region.minY) * h) - ceil((1.0 - region.maxY) * h)
            )
            guard !rect.isEmpty, rect.minX >= 0, rect.minY >= 0, rect.maxX <= w, rect.maxY <= h,
                  let crop = cgImage.cropping(to: rect) else {
                return ([], nil)
            }
            source = crop
            area = CGRect(x: rect.minX / w, y: 1.0 - rect.maxY / h, width: rect.width / w, height: rect.height / h)
        } else {
            source = cgImage
            area = CGRect(x: 0, y: 0, width: 1, height: 1)
        }

        let rgba = probeGreen ? RGBABuffer(cgImage: source, area: area, displayScale: displayScale) : nil
        var out: [ObsItem] = []
        var errOut: Error?
        let req = VNRecognizeTextRequest { r, e in
            if let e { errOut = e; return }
            guard let results = r.results as? [VNRecognizedTextObservation] else { return }
            var containerCache: [RGBABuffer.ContainerCacheKey: ContainerMetrics?] = [:]
            for o in results {
                guard let top = o.topCandidates(1).first else { continue }
                let txt = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if txt.isEmpty { continue }
                let local = o.boundingBox
                let box = CGRect(
                    x: area.minX + local.minX * area.width,
                    y: area.minY + local.minY * area.height,
                    width: local.width * area.width,
                    height: local.height * area.height
                )
                let classified = rgba?.classifySurfaceWithContainer(bbox: local, cache: &containerCache)
                let surface = classified?.surface ?? .unknown
                out.append(ObsItem(
                    text: txt,
                    x: Double(box.origin.x),
                    y: Double(box.origin.y),
                    w: Double(box.size.width),
                    h: Double(box.size.height),
                    confidence: top.confidence,
                    isGreen: surface == .greenBubble,
                    surface: surface,
                    container: classified?.container
                ))
            }
        }
        req.recognitionLevel = .accurate
        // zh-Hans + en-US handles both Simplified and Traditional Chinese cleanly without inducing
        // cross-script Traditional hallucinations on small/blurry glyphs.
        req.recognitionLanguages = ["zh-Hans", "en-US"]
        req.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: source, options: [:])
        try handler.perform([req])
        if let errOut { throw errOut }
        return (out, rgba)
    }

    /// Computes a lightweight pixel hash of the header-title region to detect chat switches even for
    /// pure-emoji contacts where OCR returns no text.
    public func computeHeaderHash(cgImage: CGImage, paneLeft: Double, paneRight: Double = 1.0, headerBottom: Double) -> String {
        let fp = computeHeaderFingerprint(cgImage: cgImage, paneLeft: paneLeft, paneRight: paneRight, headerBottom: headerBottom)
        guard !fp.isEmpty else { return "" }
        let digest = SHA256.hash(data: fp)
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static let headerFPWidth = 32
    private static let headerFPHeight = 32
    private static let headerFPChannels = 3
    private static let headerFPHeaderBytes = 2

    /// Extracts a translation-invariant, color-aware `32x32` RGB fingerprint of the foreground glyph
    /// bounding box in the left header-title strip (`0.32 * paneW`), prefixed with `[hasFG, aspectBucket]`.
    /// Tight foreground cropping gives full 32×32 resolution even on a single emoji at 3840px width
    /// (reliably separating `🙂` vs `😉` and `🐧` vs `🐱`) while absorbing 1–4px header-rect jitter!
    public func computeHeaderFingerprint(cgImage: CGImage, paneLeft: Double, paneRight: Double = 1.0, headerBottom: Double) -> [UInt8] {
        let paneW = max(0.2, min(1.0, paneRight) - paneLeft)
        let x = Int(Double(cgImage.width) * paneLeft)
        let w = max(1, Int(Double(cgImage.width) * paneW * 0.32))
        let h = max(1, Int(Double(cgImage.height) * min(0.18, max(0.04, headerBottom - 0.002))))
        guard x + w <= cgImage.width, h <= cgImage.height,
              let stripCrop = cgImage.cropping(to: CGRect(x: x, y: 0, width: w, height: h)) else {
            return []
        }

        // Step 1: Pixel-accurate scan of `stripCrop` (capped at 768x192) to locate the exact tight
        // foreground glyph/emoji bounding box without coarse-grid quantization jitter.
        let scanW = min(stripCrop.width, 768)
        let scanH = min(stripCrop.height, 192)
        var scanRGBA = [UInt8](repeating: 0, count: scanW * scanH * 4)
        let scanOK: Bool = scanRGBA.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base, width: scanW, height: scanH, bitsPerComponent: 8, bytesPerRow: scanW * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.draw(stripCrop, in: CGRect(x: 0, y: 0, width: scanW, height: scanH))
            return true
        }
        guard scanOK else { return [] }

        // Estimate background color from the four corners (robust against single-edge window dividers).
        let cornerIdx = [0, (scanW - 1) * 4, ((scanH - 1) * scanW) * 4, ((scanH - 1) * scanW + (scanW - 1)) * 4]
        let bgR = cornerIdx.map { Int(scanRGBA[$0]) }.sorted()[1]
        let bgG = cornerIdx.map { Int(scanRGBA[$0 + 1]) }.sorted()[1]
        let bgB = cornerIdx.map { Int(scanRGBA[$0 + 2]) }.sorted()[1]

        var minFX = scanW
        var maxFX = -1
        var minFY = scanH
        var maxFY = -1
        // Skip 1px outer border to ignore macOS window hairline dividers.
        if scanW >= 4 && scanH >= 4 {
            for sy in 1..<(scanH - 1) {
                for sx in 1..<(scanW - 1) {
                    let off = (sy * scanW + sx) * 4
                    let dr = abs(Int(scanRGBA[off]) - bgR)
                    let dg = abs(Int(scanRGBA[off + 1]) - bgG)
                    let db = abs(Int(scanRGBA[off + 2]) - bgB)
                    if max(dr, max(dg, db)) >= 20 {
                        if sx < minFX { minFX = sx }
                        if sx > maxFX { maxFX = sx }
                        if sy < minFY { minFY = sy }
                        if sy > maxFY { maxFY = sy }
                    }
                }
            }
        }

        let targetCrop: CGImage
        let hasFG: UInt8
        let aspectByte: UInt8
        if maxFX - minFX >= 3 && maxFY - minFY >= 3 {
            // Map exact foreground bbox (with 1px margin) back to full-res `stripCrop` coordinates,
            // using exact integer coordinates when unscaled to avoid IEEE-754 `(x / N) * N` round-off.
            let padX = 1
            let padY = 1
            let sx0 = max(0, minFX - padX)
            let sy0 = max(0, minFY - padY)
            let sx1 = min(scanW, maxFX + 1 + padX)
            let sy1 = min(scanH, maxFY + 1 + padY)
            let rx0 = (scanW == stripCrop.width) ? sx0 : max(0, Int((Double(sx0) * Double(stripCrop.width) / Double(scanW)).rounded()))
            let ry0 = (scanH == stripCrop.height) ? sy0 : max(0, Int((Double(sy0) * Double(stripCrop.height) / Double(scanH)).rounded()))
            let rx1 = (scanW == stripCrop.width) ? sx1 : min(stripCrop.width, Int((Double(sx1) * Double(stripCrop.width) / Double(scanW)).rounded()))
            let ry1 = (scanH == stripCrop.height) ? sy1 : min(stripCrop.height, Int((Double(sy1) * Double(stripCrop.height) / Double(scanH)).rounded()))
            let rw = max(1, rx1 - rx0)
            let rh = max(1, ry1 - ry0)
            if let fgCrop = stripCrop.cropping(to: CGRect(x: rx0, y: ry0, width: rw, height: rh)) {
                targetCrop = fgCrop
                hasFG = 1
                let ratio = Double(rw) / Double(max(1, rh))
                aspectByte = UInt8(min(255, max(0, Int((ratio * 32.0).rounded()))))
            } else {
                targetCrop = stripCrop
                hasFG = 0
                aspectByte = 0
            }
        } else {
            targetCrop = stripCrop
            hasFG = 0
            aspectByte = 0
        }

        let fpW = Self.headerFPWidth
        let fpH = Self.headerFPHeight
        var rgba = [UInt8](repeating: 0, count: fpW * fpH * 4)
        let ok: Bool = rgba.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base, width: fpW, height: fpH, bitsPerComponent: 8, bytesPerRow: fpW * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .high
            ctx.draw(targetCrop, in: CGRect(x: 0, y: 0, width: fpW, height: fpH))
            return true
        }
        guard ok else { return [] }
        var out = [UInt8]()
        out.reserveCapacity(Self.headerFPHeaderBytes + fpW * fpH * Self.headerFPChannels)
        out.append(hasFG)
        out.append(aspectByte)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            out.append(rgba[i])
            out.append(rgba[i + 1])
            out.append(rgba[i + 2])
        }
        return out
    }

    /// Returns `true` when two header fingerprints visually represent the same chat header.
    /// Fails closed on empty/mismatched buffers, verifies foreground presence & aspect ratio, and
    /// compares `32x32` RGB tight-cropped glyphs with ±1px sub-pixel alignment tolerance.
    public static func headerFingerprintsMatch(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard !a.isEmpty, a.count == b.count else { return false }
        let fpW = headerFPWidth
        let fpH = headerFPHeight
        let ch = headerFPChannels
        let hdr = headerFPHeaderBytes
        guard a.count == hdr + fpW * fpH * ch else {
            var changed = 0
            for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) >= 18 {
                changed += 1
                if changed > 6 { return false }
            }
            return true
        }
        // Foreground presence mismatch (empty header vs non-empty header) or large aspect change -> different chat.
        if a[0] != b[0] { return false }
        if a[0] == 1 && abs(Int(a[1]) - Int(b[1])) > 16 { return false }

        // Allow tiny ±1px alignment tolerance for sub-pixel anti-aliasing, while catching subtle
        // single-emoji eye/expression changes (`🙂` -> `😉` differs by ~140 RGB pixels in 32x32 vs 0 for shifted `🙂`).
        let maxDiffPixels = 28
        for dy in -1...1 {
            for dx in -1...1 {
                var changedPixels = 0
                var failed = false
                for y in max(0, -dy)..<min(fpH, fpH - dy) {
                    let yB = y + dy
                    for x in max(0, -dx)..<min(fpW, fpW - dx) {
                        let xB = x + dx
                        let offA = hdr + (y * fpW + x) * ch
                        let offB = hdr + (yB * fpW + xB) * ch
                        let dr = abs(Int(a[offA]) - Int(b[offB]))
                        let dg = abs(Int(a[offA + 1]) - Int(b[offB + 1]))
                        let db = abs(Int(a[offA + 2]) - Int(b[offB + 2]))
                        if max(dr, max(dg, db)) >= 24 {
                            changedPixels += 1
                            if changedPixels > maxDiffPixels {
                                failed = true
                                break
                            }
                        }
                    }
                    if failed { break }
                }
                if !failed { return true }
            }
        }
        return false
    }

    private enum HeaderTitleResult {
        case found(String)
        case empty
        case rejectedNonChat
    }

    private func detectHeaderTitleResult(
        cgImage: CGImage,
        paneLeft: Double,
        paneRight: Double = 1.0,
        headerBottom: Double
    ) throws -> HeaderTitleResult {
        let paneW = max(0.2, min(1.0, paneRight) - paneLeft)
        let clampedHeaderBottom = min(0.18, max(0.04, headerBottom - 0.002))
        let rect = CGRect(
            x: Int(Double(cgImage.width) * paneLeft),
            y: 0,
            width: max(1, Int(Double(cgImage.width) * paneW * 0.72)),
            height: max(1, Int(Double(cgImage.height) * clampedHeaderBottom))
        )
        guard let cropped = cgImage.cropping(to: rect) else { return .empty }
        let (obs, _) = try runVisionOCRWithBuffer(on: cropped, probeGreen: false)
        // Sort strictly by (x, -y) (strict weak ordering!) before clustering horizontal rows,
        // then rank row groups by vertical proximity to the header centerline.
        let candidates = obs
            .filter { $0.x <= 0.72 && $0.y >= 0.06 && ($0.y + $0.h) <= 0.95 && !Self.chromeExact.contains($0.text) }
            .sorted { lhs, rhs in
                if lhs.x != rhs.x { return lhs.x < rhs.x }
                return lhs.y > rhs.y
            }

        var groups: [[ObsItem]] = []
        for item in candidates {
            if let idx = groups.firstIndex(where: { grp in
                guard let last = grp.last else { return false }
                return abs(last.y - item.y) <= 0.16 && item.x >= last.x && (item.x - (last.x + last.w)) <= 0.08
            }) {
                groups[idx].append(item)
            } else {
                groups.append([item])
            }
        }

        groups.sort { a, b in
            let midA = a.map { $0.y + $0.h / 2.0 }.reduce(0, +) / Double(max(1, a.count))
            let midB = b.map { $0.y + $0.h / 2.0 }.reduce(0, +) / Double(max(1, b.count))
            let distA = abs(midA - 0.5)
            let distB = abs(midB - 0.5)
            if abs(distA - distB) > 0.02 { return distA < distB }
            return (a.first?.x ?? 1.0) < (b.first?.x ?? 1.0)
        }

        var sawExplicitNonChatTitle = false
        for group in groups {
            guard let first = group.first, first.x <= 0.32 else { continue }
            let fragments = group.compactMap { $0.cleaned(header: true)?.text }
            guard fragments.count == group.count else { continue }
            let joined = fragments.joined(separator: " ")
            if Self.isExplicitNonChatHeader(joined) {
                sawExplicitNonChatTitle = true
                continue
            }
            if TextSanitizer.isPlausibleChatTitle(joined, fromOCR: true) {
                return .found(joined)
            }
            // Non-plausible OCR artifacts (e.g. box glyphs "口口" from icons/emojis) are NOT explicit non-chat pages;
            // leave `sawExplicitNonChatTitle = false` so `windowTitleHint` / `fallbackSessionTitle` still work!
        }
        return sawExplicitNonChatTitle ? .rejectedNonChat : .empty
    }

    @inline(__always)
    private static func isASCIIURLScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, // 0-9
             0x41...0x5A, // A-Z
             0x61...0x7A: // a-z
            return true
        case 0x21, // !
             0x23...0x2B, // # $ % & ' ( ) * +
             0x2C...0x2F, // , - . /
             0x3A, 0x3B, 0x3D, 0x3F, 0x40, // : ; = ? @
             0x5B, 0x5D, 0x5F, 0x7E: // [ ] _ ~
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x9FFF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFFEF, 0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }

    private static func startsWithHardStructuredMarker(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }

        let prefixes = ["- ", "•", "▪", "▫", "◦", "* ", "---", "───", "===", "[", "［", "补充", ">"]
        if prefixes.contains(where: { trimmed.hasPrefix($0) }) {
            return true
        }
        // Markdown headings ("# Title", "## Subtitle") require whitespace after `#` so URL `#anchor` is preserved.
        if trimmed.range(of: #"^#{1,6}\s"#, options: .regularExpression) != nil {
            return true
        }
        // Ordered lists: "1. ", "2.中文", "1、", "1)", "1）", "(1)", "（1）", "一、"
        if trimmed.range(
            of: #"^(?:\d{1,3}(?:[、\)）]|\.(?:\s|$|[^\x00-\x7F]))|[（(]\d{1,3}[）)]|[一二三四五六七八九十]{1,3}[、\.])"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        // Chinese ordinal section markers: "第一...", "第二...", "第1行...", "第十..."
        if trimmed.range(
            of: #"^第[一二三四五六七八九十百千万\d]+"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        return false
    }

    private static func startsWithSpeakerPrefix(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        // Transcript speaker or key-value header prefix: "<speaker>:" or "<speaker>："
        return trimmed.range(
            of: #"^[^\s#?:：，。？！、；,.?!;/\\\[\]［］()（）][^\s:：，。？！、；,.?!;/\\\[\]［］()（）]{0,11}(?:\s[^\s:：，。？！、；,.?!;/\\\[\]［］()（）]{1,10})?(?:：|:(?:\s|$|[^\x00-\x7F]))"#,
            options: .regularExpression
        ) != nil
    }

    private static func shouldJoinBrokenURL(
        accumulated: String,
        prevLine: String,
        nextLine: String,
        prevRight: Double,
        maxLineRight: Double,
        urlWrapTolNorm: Double,
        bubbleWidthPt: Double,
        minWrapWidthPt: Double,
        requireDelimiterSuffix: Bool
    ) -> Bool {
        guard !prevLine.isEmpty, !nextLine.isEmpty else { return false }

        // Check the last whitespace-delimited token of the accumulated string so both 2-line URLs
        // and 3+ line URLs continuing an earlier line are handled seamlessly.
        guard let lastTokenSub = accumulated.split(whereSeparator: \.isWhitespace).last else { return false }
        let lastToken = String(lastTokenSub)
        guard let urlRange = lastToken.range(
            of: #"(?i)https?://[A-Za-z0-9._~:/?#\[\]@!$&'()*+,;=%-]*$"#,
            options: .regularExpression
        ) else {
            return false
        }
        let activeURL = String(lastToken[urlRange])
        guard let schemeSep = activeURL.range(of: "://") else { return false }
        let afterScheme = activeURL[schemeSep.upperBound...]

        // Do not glue a separate new http(s):// URL on the next line unless prevLine ended with `=`.
        let nextLower = nextLine.lowercased()
        if (nextLower.hasPrefix("http://") || nextLower.hasPrefix("https://")) && prevLine.last != "=" {
            return false
        }

        var leadingEnd = nextLine.unicodeScalars.startIndex
        while leadingEnd < nextLine.unicodeScalars.endIndex,
              isASCIIURLScalar(nextLine.unicodeScalars[leadingEnd]) {
            leadingEnd = nextLine.unicodeScalars.index(after: leadingEnd)
        }
        guard leadingEnd > nextLine.unicodeScalars.startIndex else { return false }
        let leadingURLSegment = String(nextLine.unicodeScalars[..<leadingEnd])

        let endsWithDelimiter = prevLine.last.map { urlDelimiterSuffixes.contains($0) } ?? false
        if requireDelimiterSuffix {
            guard endsWithDelimiter else { return false }
        } else if endsWithDelimiter {
            return false
        }

        // Guard bare-host URLs (no `/`, `?`, `#` after scheme+host, e.g. `https://rawmemory.app`,
        // `https://example.com`) unless nextLine starts with `/`, `?`, `#`, or `:` (with ASCII URL
        // content after it) or continues a wrapped subdomain (`https://docs.` + `github.com/en`).
        let isBareHostURL = !afterScheme.contains("/") && !afterScheme.contains("?") && !afterScheme.contains("#")
        if isBareHostURL {
            let firstNext = nextLine.first
            let startsWithHostContinuation = (firstNext == "/" || firstNext == "?" || firstNext == "#" || firstNext == ":")
                && leadingURLSegment.count >= 2
            let isSubdomainWrap = (prevLine.last == "." || prevLine.last == "-")
                && !afterScheme.dropLast().contains(".")
                && leadingURLSegment.range(of: #"^[a-z0-9-]+(?:\.[a-z0-9-]+)+(?:/.*)?$"#, options: .regularExpression) != nil
            guard startsWithHostContinuation || isSubdomainWrap else { return false }
        }

        let remainder = String(nextLine.unicodeScalars[leadingEnd...])

        if endsWithDelimiter {
            // Never swallow a genuine single-word speaker line like `"Alice: 明天开会"`.
            if leadingURLSegment.hasSuffix(":"),
               remainder.isEmpty || remainder.hasPrefix(" "),
               !leadingURLSegment.dropLast().contains(where: { urlPathQuerySeparators.contains($0) || $0 == "-" || $0 == "." })
            {
                return false
            }
            // Avoid gluing a new capitalized English prose sentence after a sentence-final "." on a short line.
            let followedByEnglishProse = remainder.hasPrefix(" ")
                && remainder.dropFirst().unicodeScalars.first.map { CharacterSet.letters.contains($0) && $0.isASCII } == true
            let isPlainCapitalizedWord = leadingURLSegment.range(of: #"^[A-Z][a-z]+$"#, options: .regularExpression) != nil
            if isPlainCapitalizedWord && followedByEnglishProse && prevLine.last == "." && prevRight < (maxLineRight - urlWrapTolNorm) {
                return false
            }
            return true
        }

        // Non-delimiter join requires the previous line to reach near the right wrap edge.
        let reachedRightEdge = prevRight >= (maxLineRight - urlWrapTolNorm)
        guard reachedRightEdge else { return false }

        // Reject lone structural prefixes (e.g. `#` before CJK `#话题`).
        if leadingURLSegment == "#" || leadingURLSegment == "?" || leadingURLSegment == "/" {
            return false
        }

        // Require a real wrap width unless nextLine explicitly starts a URL fragment or query (`#anchor` / `?query`).
        let startsWithExplicitAnchorOrQuery = (nextLine.first == "#" || nextLine.first == "?") && leadingURLSegment.count >= 2
        if !startsWithExplicitAnchorOrQuery {
            guard bubbleWidthPt >= minWrapWidthPt else { return false }
        }

        // Only join non-delimiter continuations if the leading URL token carries a path/query separator
        // (`/`, `?`, `&`, `=`, `#`, `_`, `%`) or continues a path segment after an existing `/` with no
        // whitespace/prose following it (preventing joins onto `macOS 客户端`, `v0.6.1 已发布`, `API 价格`).
        let hasURLSeparator = leadingURLSegment.contains(where: { urlPathQuerySeparators.contains($0) })
        let isPurePathContinuation = !isBareHostURL && leadingEnd == nextLine.unicodeScalars.endIndex
        return hasURLSeparator || isPurePathContinuation
    }

    private static func shouldJoinSoftWrappedCJK(
        prevLine: String,
        nextLine: String,
        prevRight: Double,
        maxLineRight: Double,
        cjkWrapTolNorm: Double,
        bubbleWidthPt: Double
    ) -> Bool {
        guard bubbleWidthPt >= 180.0 else { return false }
        guard prevRight >= (maxLineRight - cjkWrapTolNorm) else { return false }
        guard let prevLastChar = prevLine.last,
              let prevLastScalar = prevLine.unicodeScalars.last,
              let nextFirstChar = nextLine.first,
              let nextFirstScalar = nextLine.unicodeScalars.first else {
            return false
        }
        guard !cjkNoJoinTrailing.contains(prevLastChar) else { return false }
        guard isCJKScalar(prevLastScalar) else { return false }
        guard isCJKScalar(nextFirstScalar) || cjkJoinLeadingPunctuation.contains(nextFirstChar) else {
            return false
        }
        return true
    }

    /// Assembles multi-line bubble text while unwrapping soft-wrapped broken URLs and CJK prose lines,
    /// preserving explicit paragraph breaks, structured list/header/speaker markers, and compact cards.
    public static func joinBubbleLines(
        lines: [String],
        lineBoxes: [CGRect],
        paneWidth: Double,
        logicalWindowWidthPt: Double,
        containerWidthPt: Double? = nil,
        preserveLineBreaks: Bool = false
    ) -> String {
        guard lines.count >= 2 else {
            return lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        if preserveLineBreaks || lineBoxes.count != lines.count {
            return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let safeWindowW = max(320.0, logicalWindowWidthPt)
        let safePaneW = max(0.15, min(1.0, paneWidth))
        let avgLineH = lineBoxes.reduce(0.0) { $0 + Double($1.height) } / Double(lineBoxes.count)
        let minLineLeft = lineBoxes.map { Double($0.minX) }.min() ?? 0.0
        let maxLineRight = lineBoxes.map { Double($0.maxX) }.max() ?? 0.0
        let textSpanPt = (maxLineRight - minLineLeft) * safeWindowW
        let bubbleWidthPt = containerWidthPt ?? textSpanPt

        let urlWrapTolNorm = 40.0 / safeWindowW
        let urlMinWrapWidthPt = max(240.0, min(320.0, safePaneW * safeWindowW * 0.45))
        let cjkWrapTolNorm = max(26.0 / safeWindowW, min(32.0 / safeWindowW, 0.032 * safePaneW))

        var result = lines[0].trimmingCharacters(in: .whitespacesAndNewlines)
        for i in 1..<lines.count {
            let prevRaw = lines[i - 1].trimmingCharacters(in: .whitespacesAndNewlines)
            let nextRaw = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !nextRaw.isEmpty else { continue }
            if result.isEmpty {
                result = nextRaw
                continue
            }

            let prevBox = lineBoxes[i - 1]
            let nextBox = lineBoxes[i]
            let gapNorm = Double(prevBox.minY - nextBox.maxY)

            if (avgLineH > 0 && gapNorm > avgLineH * 1.15) || startsWithHardStructuredMarker(nextRaw) {
                result += "\n" + nextRaw
                continue
            }

            let prevRight = Double(prevBox.maxX)

            // Evaluate explicit delimiter-ended broken URLs before generic `<word>:` speaker checks
            // so e.g. `"https://github.com/org/wechat-\nfor-agent 说明：详情"` unwraps cleanly.
            if shouldJoinBrokenURL(
                accumulated: result,
                prevLine: prevRaw,
                nextLine: nextRaw,
                prevRight: prevRight,
                maxLineRight: maxLineRight,
                urlWrapTolNorm: urlWrapTolNorm,
                bubbleWidthPt: bubbleWidthPt,
                minWrapWidthPt: urlMinWrapWidthPt,
                requireDelimiterSuffix: true
            ) {
                result += nextRaw
                continue
            }

            if startsWithSpeakerPrefix(nextRaw) {
                result += "\n" + nextRaw
                continue
            }

            if shouldJoinBrokenURL(
                accumulated: result,
                prevLine: prevRaw,
                nextLine: nextRaw,
                prevRight: prevRight,
                maxLineRight: maxLineRight,
                urlWrapTolNorm: urlWrapTolNorm,
                bubbleWidthPt: bubbleWidthPt,
                minWrapWidthPt: urlMinWrapWidthPt,
                requireDelimiterSuffix: false
            ) {
                result += nextRaw
                continue
            }

            if shouldJoinSoftWrappedCJK(
                prevLine: prevRaw,
                nextLine: nextRaw,
                prevRight: prevRight,
                maxLineRight: maxLineRight,
                cjkWrapTolNorm: cjkWrapTolNorm,
                bubbleWidthPt: bubbleWidthPt
            ) {
                result += nextRaw
                continue
            }

            result += "\n" + nextRaw
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func buildBubbles(
        observations: [ObsItem],
        paneLeft: Double,
        paneRight: Double = 1.0,
        inputFloor: Double,
        chatTopY: Double = 0.925,
        isGroup: Bool,
        rgba: RGBABuffer?,
        logicalWindowSize: CGSize? = nil
    ) -> [CapturedBubble] {
        buildBubblesWithDiagnostics(
            observations: observations,
            paneLeft: paneLeft,
            paneRight: paneRight,
            inputFloor: inputFloor,
            chatTopY: chatTopY,
            isGroup: isGroup,
            rgba: rgba,
            logicalWindowSize: logicalWindowSize,
            detectMediaRegions: false
        ).positionedBubbles.map(\.bubble)
    }

    private struct MediaItemContext {
        let region: DetectedMediaRegion
        let timeLabel: String?
        let senderLabel: String?
    }

    private struct BuildBubblesDiagnostics {
        let positionedBubbles: [(sortY: Double, bubble: CapturedBubble)]
        let skippedMediaCount: Int
        let mediaItems: [MediaItemContext]
        let inferredIsGroup: Bool
    }

    private func buildBubblesWithDiagnostics(
        observations: [ObsItem],
        paneLeft: Double,
        paneRight: Double = 1.0,
        inputFloor: Double,
        chatTopY: Double,
        isGroup: Bool,
        rgba: RGBABuffer?,
        logicalWindowSize: CGSize?,
        detectMediaRegions: Bool
    ) -> BuildBubblesDiagnostics {
        let clampedRight = max(paneLeft + 0.15, min(1.0, paneRight))
        let paneWidth = max(0.2, clampedRight - paneLeft)
        let hasSurfaceInfo = (rgba != nil)
        let eps = 1e-4

        // Scale min text height & avatar gutter by actual pixel / point dimensions instead of fixed window ratios
        // so tall (1050-1300pt) and wide (2000pt) displays never drop real senders, timestamps, or short replies.
        let minNormalizedHeight: Double
        let avatarGutterRatio: Double
        let logicalHeightPt: Double
        let logicalWidthPt: Double
        if let rgba, rgba.area.height > 0.05, rgba.area.width > 0.05 {
            let fullPixelH = Double(rgba.height) / Double(rgba.area.height)
            let fullPixelW = Double(rgba.width) / Double(rgba.area.width)
            let scale: Double
            if let sz = logicalWindowSize, sz.height > 100 {
                scale = max(1.0, fullPixelH / Double(sz.height))
            } else {
                scale = (fullPixelW >= 1500 || fullPixelH >= 1200) ? 2.0 : 1.0
            }
            logicalHeightPt = fullPixelH / scale
            logicalWidthPt = fullPixelW / scale
            // Reject only ultra-tiny sub-6.5pt text inside thumbnails at pre-filter; message bubbles further enforce
            // >= 9.5pt below to drop shrunk same-theme WeChat-in-WeChat screenshot mini-bubbles (~7pt).
            minNormalizedHeight = (6.5 * scale) / max(1.0, fullPixelH)
            let logicalPaneW = (Double(rgba.width) / scale)
            avatarGutterRatio = min(0.062, 54.0 / max(320.0, logicalPaneW))
        } else {
            minNormalizedHeight = 0.0
            avatarGutterRatio = 0.062
            logicalHeightPt = logicalWindowSize.map { Double($0.height) } ?? 800.0
            logicalWidthPt = logicalWindowSize.map { Double($0.width) } ?? 1200.0
        }

        // Estimate the chat's actual body text line height (`refBodyLinePt`) using the MEDIAN of crisp,
        // unclipped, emoji-free verified bubble observations so neither a single tall emoji/title outlier nor
        // a multi-line small-print screenshot can skew the reference body font size.
        let refBodyLinePt: Double = {
            guard hasSurfaceInfo else { return 0.0 }
            let edgePad = 10.0 / max(400.0, logicalHeightPt)
            var primarySamples: [Double] = []
            var fallbackSamples: [Double] = []
            for raw in observations {
                guard raw.surface == .greenBubble || raw.surface == .peerBubble else { continue }
                guard raw.confidence >= 0.50 else { continue }
                guard raw.y > inputFloor + edgePad && (raw.y + raw.h) < chatTopY - edgePad else { continue }
                let hasEmoji = raw.text.unicodeScalars.contains {
                    (0x1F300...0x1FAFF).contains($0.value) || ($0.value >= 0x2600 && $0.properties.isEmoji)
                }
                guard !hasEmoji else { continue }
                let pt = raw.h * logicalHeightPt
                guard pt >= 13.0 && pt <= 42.0 else { continue }
                if let c = raw.container, !raw.isGreen {
                    if c.hasNestedNeutralZone || c.hasInteriorGreen || c.hasInteriorHDivider || c.hasInteriorVLine {
                        continue
                    }
                    if c.heightPt <= 95.0 {
                        primarySamples.append(pt)
                    } else {
                        fallbackSamples.append(pt)
                    }
                } else {
                    primarySamples.append(pt)
                }
            }
            var chosen = primarySamples.isEmpty ? fallbackSamples : primarySamples
            guard !chosen.isEmpty else { return 0.0 }
            chosen.sort()
            let median = chosen[chosen.count / 2]
            return min(40.0, max(14.0, median))
        }()

        var skippedMediaBands = Set<Int>()
        var chatObs: [ObsItem] = []
        for raw in observations {
            if raw.x < paneLeft - eps || raw.x + raw.w > clampedRight + eps { continue }
            if raw.y < inputFloor - eps || raw.y + raw.h > chatTopY + eps { continue }
            let relLeft = (raw.x - paneLeft) / paneWidth
            let relRight = (raw.x + raw.w - paneLeft) / paneWidth
            if relRight <= avatarGutterRatio || relLeft >= (1.0 - avatarGutterRatio) { continue }
            if hasSurfaceInfo && raw.surface == .nonBubble {
                if raw.confidence >= 0.30 && raw.text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 {
                    skippedMediaBands.insert(Int((raw.y * 12.0).rounded()))
                }
                continue
            }
            if hasSurfaceInfo && raw.h < minNormalizedHeight {
                if raw.confidence >= 0.30 && raw.text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 {
                    skippedMediaBands.insert(Int((raw.y * 12.0).rounded()))
                }
                continue
            }
            if let cleaned = raw.cleaned() {
                // Reject shrunken CJK/tall mini-bubbles (~5-8.5pt) inside same-theme WeChat-in-WeChat screenshots,
                // while preserving genuine lowercase-only English messages ("no", "now", "x.com", whose x-height
                // is ~7.5-9pt) and real link/file card subtitles.
                let linePt = cleaned.h * logicalHeightPt
                let hasTallGlyphs = cleaned.text.unicodeScalars.contains { s in
                    s.value >= 0x2E80 || CharacterSet.uppercaseLetters.contains(s)
                }
                let bubbleMinPt = hasTallGlyphs ? 9.5 : 6.5
                if hasSurfaceInfo && (cleaned.surface == .greenBubble || cleaned.surface == .peerBubble) && linePt < bubbleMinPt {
                    skippedMediaBands.insert(Int((cleaned.y * 12.0).rounded()))
                    continue
                }
                // Drop individual lines physically sliced in half right against the top/bottom viewport clip mask
                // (e.g. half-cut CJK characters reading as gibberish or tiny "00" slivers), while the enclosing
                // container's `isTopClipped` / `isBotClipped` still marks the bubble clipped for TimelineStitcher.
                if hasSurfaceInfo, cleaned.surface == .greenBubble || cleaned.surface == .peerBubble {
                    let topGapPt = max(0.0, chatTopY - (cleaned.y + cleaned.h)) * logicalHeightPt
                    let botGapPt = max(0.0, cleaned.y - inputFloor) * logicalHeightPt
                    let flushEdge = (topGapPt <= 2.5 || botGapPt <= 2.5)
                    let nearEdge = (topGapPt <= 6.0 || botGapPt <= 6.0)
                    let shorterThanBody = refBodyLinePt >= 15.0 && linePt < refBodyLinePt * 0.88
                    let isEdgeSlicedGlyphs = (flushEdge && (cleaned.confidence <= 0.55 || cleaned.text.count <= 3 || shorterThanBody))
                        || (nearEdge && cleaned.confidence <= 0.35 && shorterThanBody)
                    if isEdgeSlicedGlyphs {
                        continue
                    }
                }
                chatObs.append(cleaned)
            }
        }

        // Group observations into visual rows BEFORE sorting left-to-right so sub-pixel vertical jitter
        // (e.g. right fragment y slightly higher than left fragment by 0.001-0.010) never reverses or splits a line.
        let sortedByY = chatObs.sorted { ($0.y + $0.h / 2.0) > ($1.y + $1.h / 2.0) }
        var visualRows: [[ObsItem]] = []
        for ob in sortedByY {
            let obMid = ob.y + ob.h / 2.0
            if let rowIdx = visualRows.firstIndex(where: { row in
                guard let first = row.first else { return false }
                let rowMid = first.y + first.h / 2.0
                return abs(rowMid - obMid) <= 0.012
            }) {
                visualRows[rowIdx].append(ob)
            } else {
                visualRows.append([ob])
            }
        }

        // Merge adjacent horizontal fragments on each visual row left-to-right
        var lines: [ObsItem] = []
        for row in visualRows {
            let ordered = row.sorted { $0.x < $1.x }
            var rowLines: [ObsItem] = []
            for ob in ordered {
                if var prev = rowLines.last,
                   (ob.x - (prev.x + prev.w)) <= 0.08,
                   prev.isGreen == ob.isGreen,
                   prev.surface == ob.surface
                {
                    // Drop tiny app-icon micro-text strictly inside compact non-green cards directly left of
                    // a full-size footer label (e.g. 10pt logo "小红书" or high-conf icon OCR "小书" beside
                    // "小红书"), never touching green bubbles or normal prose prefixes like "no 我不同意".
                    let gapX = ob.x - (prev.x + prev.w)
                    let prevPt = prev.h * logicalHeightPt
                    let isCardSized = (prev.container?.isCardSized ?? ob.container?.isCardSized ?? false)
                    let isGenericMicroIcon = !prev.isGreen && isCardSized
                        && gapX <= 0.025
                        && ob.confidence >= 0.70
                        && prev.h < ob.h * 0.62 && prev.w <= ob.w * 0.70 && prev.confidence <= 0.50
                        && (prev.text == ob.text || (prevPt <= 12.0 && prev.text.count <= 3))
                    let prevTrim = prev.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let obTrim = ob.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isCompactPlatformBadge: Bool = {
                        guard !prev.isGreen && isCardSized
                            && gapX <= 0.035
                            && ob.confidence >= 0.65
                            && !prevTrim.isEmpty && prevTrim.count <= 3
                            && Self.cardFooterPlatformBadges.contains(obTrim) else {
                            return false
                        }
                        if prevTrim == obTrim { return true }
                        let obScalars = Set(obTrim.unicodeScalars.filter { !$0.properties.isWhitespace })
                        let prevNonWS = prevTrim.unicodeScalars.filter { !$0.properties.isWhitespace }
                        if !prevNonWS.isEmpty && prevNonWS.allSatisfy({ obScalars.contains($0) }) {
                            return true
                        }
                        return prev.h <= ob.h * 0.85 && prev.w <= ob.w * 0.85 && prevPt <= 15.0
                    }()
                    if isGenericMicroIcon || isCompactPlatformBadge {
                        var replacement = ob
                        if replacement.container == nil { replacement.container = prev.container }
                        rowLines[rowLines.count - 1] = replacement
                        continue
                    }
                    let prevLen = max(1, prev.text.count)
                    let obLen = max(1, ob.text.count)
                    prev.text = "\(prev.text) \(ob.text)".trimmingCharacters(in: .whitespaces)
                    let minY = min(prev.y, ob.y)
                    let maxY = max(prev.y + prev.h, ob.y + ob.h)
                    prev.w = max(prev.w, (ob.x + ob.w) - prev.x)
                    prev.y = minY
                    prev.h = maxY - minY
                    prev.confidence = (prev.confidence * Float(prevLen) + ob.confidence * Float(obLen)) / Float(prevLen + obLen)
                    if prev.container == nil { prev.container = ob.container }
                    rowLines[rowLines.count - 1] = prev
                } else {
                    rowLines.append(ob)
                }
            }
            lines.append(contentsOf: rowLines)
        }

        struct WorkingBubble {
            var side: BubbleSide
            var senderLabel: String?
            var lines: [String]
            var lineBoxes: [CGRect]
            var lineHeightsPt: [Double]
            var confidences: [Float]
            var yTop: Double
            var yBottom: Double
            var lastBox: CGRect
            var isGreen: Bool
            var isQuoteChip: Bool
            var maxRelWidth: Double
            var maxLinePt: Double
            var minRelLeft: Double
            var maxRelRight: Double
            var container: ContainerMetrics?
            var anyTopClipped: Bool = false
            var anyBotClipped: Bool = false
            var timeLabel: String?
        }

        var working: [WorkingBubble] = []
        var pendingSender: (text: String, y: Double, xLeftPt: Double, fromCanvas: Bool)? = nil
        var currentTimeDivider: String? = nil
        var sawTimeDivider = false
        var timeDividerEvents: [(yNorm: Double, label: String)] = []
        var canvasSenderEvents: [(yNorm: Double, xLeftPt: Double, label: String)] = []
        var excludedYRanges: [(yT: Int, yB: Int)] = []
        var senderExcludedYRanges: [(yT: Int, yB: Int)] = []
        let puncChars = CharacterSet(charactersIn: "。？！?!，,")
        // Scale group sender nickname ceiling proportionally to the chat's actual body text height so
        // macOS WeChat's Font Size slider (where body is 26-36pt and real nicknames with Latin descenders
        // or underscores can reach ~0.90-1.00x of tight CJK body height) never drops group member names as
        // "meme stickers", while still rejecting bold transparent stickers (>= 1.4x body height, e.g. 28-50pt).
        let maxSenderLinePt: Double = {
            if refBodyLinePt >= 16.0 {
                return min(34.0, max(21.0, refBodyLinePt * 1.02))
            } else if refBodyLinePt > 0.0 {
                return 21.0
            }
            return 25.5
        }()

        func obsYRangePx(_ ln: ObsItem) -> (yT: Int, yB: Int)? {
            guard let rgba, rgba.area.height > 1e-6 else { return nil }
            let localTop = (ln.y + ln.h - Double(rgba.area.minY)) / Double(rgba.area.height)
            let localBot = (ln.y - Double(rgba.area.minY)) / Double(rgba.area.height)
            let pyT = max(0, min(rgba.height - 1, Int((1.0 - localTop) * Double(rgba.height))))
            let pyB = max(pyT, min(rgba.height - 1, Int((1.0 - localBot) * Double(rgba.height))))
            return (pyT, pyB)
        }

        func recordExcludedObsY(_ ln: ObsItem) {
            if let r = obsYRangePx(ln) { excludedYRanges.append(r) }
        }

        for ln in lines {
            let txt = ln.text
            guard OCRQuality.accepts(txt) else { continue }
            let marker = TextSanitizer.uiMarker(txt)
            if marker.hasPrefix("[草稿]") { continue }
            if Self.chromeExact.contains(marker) || TextSanitizer.noiseMessageExact.contains(marker) { continue }

            let relLeft = (ln.x - paneLeft) / paneWidth
            let relRight = (ln.x + ln.w - paneLeft) / paneWidth
            let relCenter = (relLeft + relRight) / 2.0
            let relWidth = ln.w / paneWidth
            let linePt = ln.h * logicalHeightPt

            // Preserve WeChat centered timestamp dividers instead of emitting them as messages!
            if !ln.isGreen,
               relCenter >= 0.28 && relCenter <= 0.74 && relWidth <= 0.45,
               (!hasSurfaceInfo || ln.surface == .canvas),
               txt.range(of: Self.timeDividerPattern, options: .regularExpression) != nil
            {
                sawTimeDivider = true
                let label = TextSanitizer.singleLine(txt)
                currentTimeDivider = label
                timeDividerEvents.append((ln.y, label))
                recordExcludedObsY(ln)
                pendingSender = nil
                continue
            }

            // When RGBA surface classification is active:
            // - `.canvas` lines can ONLY serve as group sender labels (scaled to `maxSenderLinePt`) directly
            //   above a peer bubble in the peer-nickname column.
            // - System notices ("拍了拍", "撤回了一条消息", "加入了群聊") and big transparent meme stickers
            //   (`> maxSenderLinePt`) must NEVER become a fake sender name for the next message!
            if hasSurfaceInfo && ln.surface == .canvas {
                let lowerTxt = txt.lowercased()
                let isSystemCanvasNotice = TextSanitizer.isSystemOrStickerNoise(txt)
                    || txt.contains("撤回了一条消息")
                    || txt.contains("拍了拍")
                    || txt.contains("加入了群聊")
                    || txt.contains("邀请") && txt.contains("群聊")
                    || txt.contains("修改群名为")
                    || txt.contains("开启了朋友验证")
                    || txt.contains("以下为新消息")
                if isSystemCanvasNotice {
                    recordExcludedObsY(ln)
                    pendingSender = nil
                    continue
                }
                let xFromPaneLeftPt = (ln.x - paneLeft) * logicalWidthPt
                // Strict point-based left peer-nickname column (36..128pt right of sidebar) prevents wide-window
                // centered system notices from ever registering as fake sender labels.
                let isInPeerNicknameColumn = xFromPaneLeftPt >= 36.0 && xFromPaneLeftPt <= 128.0
                let looksLikeProseSentence = txt.count > 18 && txt.contains("。")
                let containsURL = lowerTxt.contains("http://") || lowerTxt.contains("https://")
                if isInPeerNicknameColumn && txt.count <= 40 && linePt <= maxSenderLinePt
                    && !looksLikeProseSentence && !containsURL
                {
                    let cleanedSender = TextSanitizer.singleLine(txt)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "'’‘`·•|"))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanedSender.isEmpty {
                        pendingSender = (cleanedSender, ln.y, xFromPaneLeftPt, true)
                        canvasSenderEvents.append((ln.y, xFromPaneLeftPt, cleanedSender))
                        if let r = obsYRangePx(ln) {
                            senderExcludedYRanges.append(r)
                        }
                    }
                } else if linePt > maxSenderLinePt {
                    pendingSender = nil
                    skippedMediaBands.insert(Int((ln.y * 12.0).rounded()))
                }
                continue
            }

            // Self-sent messages are either WeChat green or right-anchored.
            // When `rgba` + `container` are available, decide side strictly from the enclosing container's
            // left vs right gutter anchor so a single long line inside a peer bubble/card on a compact pane
            // can NEVER flip to `.selfUser` and shatter one bubble/card into alternating speakers!
            let boxRelLeft: Double
            let boxRelRight: Double
            var side: BubbleSide
            if let rgba, let c = ln.container, rgba.width > 0 {
                boxRelLeft = Double(c.boxL) / Double(rgba.width)
                boxRelRight = Double(c.boxR) / Double(rgba.width)
                if ln.isGreen {
                    side = .selfUser
                } else {
                    let paneWidthPt = Double(rgba.width) / max(1.0, c.displayScale)
                    let boxLeftPt = Double(c.boxL) / max(1.0, c.displayScale)
                    let boxRightInsetPt = Double(max(0, rgba.width - c.boxR)) / max(1.0, c.displayScale)
                    let maxRightGutterPt = min(122.0, max(92.0, paneWidthPt * 0.25))
                    let containerRightAnchored: Bool
                    if paneWidthPt >= 360.0 {
                        // Real non-green self cards/quotes stop at the right self-avatar gutter (>= 44pt inset)
                        // and start further right than peer bubbles (> max(76pt, boxRightInsetPt + 12pt)),
                        // preserving symmetric peer/self alignment even on compact 460pt panes (e.g. 310pt self card at 84pt).
                        containerRightAnchored = boxRightInsetPt >= 44.0
                            && boxRightInsetPt <= maxRightGutterPt
                            && boxLeftPt > max(76.0, boxRightInsetPt + 12.0)
                    } else {
                        containerRightAnchored = boxRelRight >= 0.80 && (boxRelLeft >= 0.30 || (1.0 - boxRelRight) < (boxRelLeft - 0.03))
                    }
                    side = containerRightAnchored ? .selfUser : .peer
                }
            } else {
                boxRelLeft = relLeft
                boxRelRight = relRight
                let isRightAnchored = relRight >= 0.80 && (relLeft >= 0.30 || (1.0 - relRight) < (relLeft - 0.03))
                side = (ln.isGreen || isRightAnchored || relLeft >= 0.48) ? .selfUser : .peer
            }

            // Standalone shrunk mini-bubbles (< 33pt unclipped container height) inside same-theme WeChat-in-WeChat
            // screenshots are rejected unless they are genuine quoted-reply chips tucked directly beneath a full-size bubble!
            var isQuoteChip = false
            if hasSurfaceInfo, let c = ln.container, !c.isTopClipped && !c.isBotClipped && c.heightPt < 33.0 {
                let yTopNow = ln.y + ln.h
                if let prev = working.last {
                    let sameContainer = prev.container.map { abs($0.boxT - c.boxT) <= 4 && abs($0.boxB - c.boxB) <= 4 } ?? false
                    let prevHeightPt = prev.container?.heightPt ?? ((prev.yTop - prev.yBottom) * logicalHeightPt + 20.0)
                    let containerGapPt: Double
                    if let pc = prev.container {
                        containerGapPt = Double(c.boxT - pc.boxB) / max(1.0, c.displayScale)
                    } else {
                        containerGapPt = (prev.yBottom - yTopNow) * logicalHeightPt - 14.0
                    }
                    let alignedWithPrev = (prev.side == .peer && abs(boxRelLeft - prev.minRelLeft) <= 0.12)
                        || (prev.side == .selfUser && (abs(boxRelRight - prev.maxRelRight) <= 0.12 || boxRelRight >= 0.80))
                    if sameContainer || (prevHeightPt >= 33.0 && containerGapPt >= -4.0 && containerGapPt <= 16.0 && alignedWithPrev) {
                        isQuoteChip = true
                        // Valid quote chip directly beneath parent bubble — inherit selfUser if parent is selfUser
                        if prev.side == .selfUser && boxRelRight >= 0.78 {
                            side = .selfUser
                        }
                    } else {
                        skippedMediaBands.insert(Int((ln.y * 12.0).rounded()))
                        continue
                    }
                } else {
                    skippedMediaBands.insert(Int((ln.y * 12.0).rounded()))
                    continue
                }
            }

            // Legacy fallback for synthetic `rgba == nil` tests only; when `rgba != nil`, lines inside a
            // `.peerBubble` are ALWAYS message content and NEVER mistaken for a group sender label!
            if !hasSurfaceInfo && side == .peer && isGroup && relLeft <= 0.20 && txt.count <= 18
                && txt.rangeOfCharacter(from: puncChars) == nil && !txt.contains("http")
                && pendingSender == nil
                && (working.isEmpty || working.last!.side != .peer || (working.last!.yBottom - (ln.y + ln.h)) > max(0.032, ln.h * 1.9))
            {
                let xFromPaneLeftPt = (ln.x - paneLeft) * logicalWidthPt
                pendingSender = (TextSanitizer.singleLine(txt), ln.y, xFromPaneLeftPt, false)
                continue
            }

            let yTop = ln.y + ln.h
            // When `rgba != nil`, `hasBubbleGap` strictly prevents merging two separate bubbles separated by canvas,
            // so allow a slightly larger intra-card gap so web link cards (Title + Desc + Source) and file cards
            // (Filename + Size) always merge cleanly into one bubble. Also tolerate 1-2px vertical bounding-box
            // overlap between tightly wrapped lines on 2x Retina (`-min(0.008, ln.h * 0.35)`).
            let maxGap = hasSurfaceInfo ? max(0.038, ln.h * 2.4) : max(0.026, ln.h * 1.65)
            let minGap = -min(0.008, ln.h * 0.35)
            let lineBox = CGRect(x: ln.x, y: ln.y, width: ln.w, height: ln.h)

            let sameContainerAsPrev: Bool = {
                guard let prev = working.last, let pc = prev.container, let c = ln.container else { return false }
                return abs(pc.boxL - c.boxL) <= 6
                    && abs(pc.boxR - c.boxR) <= 6
                    && abs(pc.boxT - c.boxT) <= 6
                    && abs(pc.boxB - c.boxB) <= 6
            }()
            let effectiveMaxGap = sameContainerAsPrev ? max(0.12, ln.h * 6.0) : maxGap

            if var prev = working.last, prev.side == side, prev.isGreen == ln.isGreen,
               prev.timeLabel == currentTimeDivider,
               (pendingSender == nil || (!isGroup && sameContainerAsPrev)),
               (prev.yBottom - yTop) >= minGap,
               (prev.yBottom - yTop) <= effectiveMaxGap,
               !(rgba?.hasBubbleGap(prevBox: prev.lastBox, nextBox: lineBox, isGreen: ln.isGreen) ?? false)
            {
                if !isGroup && sameContainerAsPrev {
                    pendingSender = nil
                }
                prev.lines.append(txt)
                prev.lineBoxes.append(lineBox)
                prev.lineHeightsPt.append(linePt)
                prev.confidences.append(ln.confidence)
                prev.yBottom = min(prev.yBottom, ln.y)
                prev.lastBox = lineBox
                prev.maxRelWidth = max(prev.maxRelWidth, relWidth)
                prev.maxLinePt = max(prev.maxLinePt, linePt)
                prev.minRelLeft = min(prev.minRelLeft, relLeft)
                prev.maxRelRight = max(prev.maxRelRight, relRight)
                if prev.container == nil { prev.container = ln.container }
                if ln.container?.isTopClipped == true { prev.anyTopClipped = true }
                if ln.container?.isBotClipped == true { prev.anyBotClipped = true }
                working[working.count - 1] = prev
            } else {
                var senderLbl: String? = nil
                if let p = pendingSender {
                    let bubbleTextLeftPt = (ln.x - paneLeft) * logicalWidthPt
                    let senderAttachesToPeer: Bool = {
                        guard side == .peer else { return false }
                        if hasSurfaceInfo, let rgba, let c = ln.container, rgba.height > 0 {
                            let containerTopVisionY = Double(rgba.area.minY) + (1.0 - Double(c.boxT) / Double(rgba.height)) * Double(rgba.area.height)
                            let containerGapPt = (p.y - containerTopVisionY) * logicalHeightPt
                            let containerLeftPt = Double(c.boxL) / max(1.0, c.displayScale)
                            let horizAligned = abs(p.xLeftPt - containerLeftPt) <= 34.0 || abs(p.xLeftPt - bubbleTextLeftPt) <= 38.0
                            let maxContainerGapPt = max(28.0, refBodyLinePt * 1.15)
                            return containerGapPt >= -6.0 && containerGapPt <= maxContainerGapPt && horizAligned
                        }
                        let textGapPt = (p.y - yTop) * logicalHeightPt
                        let maxTextGapPt = max(48.0, refBodyLinePt * 2.1)
                        let horizAligned = !hasSurfaceInfo || abs(p.xLeftPt - bubbleTextLeftPt) <= 42.0
                        return textGapPt >= -6.0 && textGapPt <= maxTextGapPt && horizAligned
                    }()
                    if senderAttachesToPeer {
                        senderLbl = p.text
                    } else if !p.fromCanvas {
                        // Only flush unattached buffered text when we lacked surface info; canvas-only text
                        // without a peer bubble below it is non-bubble UI/sticker text and is safely dropped.
                        let pBox = CGRect(x: paneLeft, y: p.y, width: paneWidth * 0.25, height: 0.02)
                        working.append(WorkingBubble(
                            side: .peer, senderLabel: nil, lines: [p.text],
                            lineBoxes: [pBox], lineHeightsPt: [14.0], confidences: [1.0],
                            yTop: p.y + 0.02, yBottom: p.y, lastBox: pBox,
                            isGreen: false, isQuoteChip: false, maxRelWidth: 0.25, maxLinePt: 14.0,
                            minRelLeft: 0.0, maxRelRight: 0.25, container: nil,
                            timeLabel: currentTimeDivider
                        ))
                    }
                    pendingSender = nil
                }
                working.append(WorkingBubble(
                    side: side, senderLabel: senderLbl, lines: [txt],
                    lineBoxes: [lineBox], lineHeightsPt: [linePt], confidences: [ln.confidence],
                    yTop: yTop, yBottom: ln.y, lastBox: lineBox,
                    isGreen: ln.isGreen, isQuoteChip: isQuoteChip, maxRelWidth: relWidth, maxLinePt: linePt,
                    minRelLeft: relLeft, maxRelRight: relRight, container: ln.container,
                    anyTopClipped: ln.container?.isTopClipped ?? false,
                    anyBotClipped: ln.container?.isBotClipped ?? false,
                    timeLabel: currentTimeDivider
                ))
            }
        }

        if let p = pendingSender, !p.fromCanvas {
            let pBox = CGRect(x: paneLeft, y: p.y, width: paneWidth * 0.25, height: 0.02)
            working.append(WorkingBubble(
                side: .peer, senderLabel: nil, lines: [p.text],
                lineBoxes: [pBox], lineHeightsPt: [14.0], confidences: [1.0],
                yTop: p.y + 0.02, yBottom: p.y, lastBox: pBox,
                isGreen: false, isQuoteChip: false, maxRelWidth: 0.25, maxLinePt: 14.0,
                minRelLeft: 0.0, maxRelRight: 0.25, container: nil,
                timeLabel: currentTimeDivider
            ))
        }

        // Sanity guard against full-width non-chat pages (skip when empty so pure-image frames still detect media).
        if !working.isEmpty {
            let greenCount = working.filter(\.isGreen).count
            let selfCount = working.filter { $0.side == .selfUser }.count
            if greenCount == 0 && !sawTimeDivider && selfCount == 0 && working.count >= 4 {
                let avgRelW = working.reduce(0.0) { $0 + $1.maxRelWidth } / Double(working.count)
                if avgRelW > 0.65 {
                    return BuildBubblesDiagnostics(positionedBubbles: [], skippedMediaCount: skippedMediaBands.count, mediaItems: [], inferredIsGroup: false)
                }
            }
        } else if !detectMediaRegions {
            return BuildBubblesDiagnostics(positionedBubbles: [], skippedMediaCount: skippedMediaBands.count, mediaItems: [], inferredIsGroup: false)
        }

        // Point-scaled edge-clip threshold (~13pt) so tall 1300pt displays never false-positive `isTopClipped`
        // on unclipped first bubbles while still catching genuinely clipped edge bubbles cleanly.
        let clipMarginNorm = min(0.022, 13.0 / max(400.0, logicalHeightPt))
        let topClipThreshold = chatTopY - clipMarginNorm
        let bottomClipThreshold = inputFloor + clipMarginNorm

        func looksLikeForwardCard(_ lines: [String]) -> Bool {
            if let first = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) {
                let lower = first.lowercased()
                if first.hasSuffix("聊天记录") || lower.hasSuffix("chat history") || lower.hasPrefix("chat history") {
                    return true
                }
            }
            if let last = lines.last?.trimmingCharacters(in: .whitespacesAndNewlines) {
                let lower = last.lowercased()
                if last == "聊天记录" || lower == "chat history" {
                    return true
                }
            }
            return false
        }

        func looksLikeFileAttachmentCard(_ lines: [String]) -> Bool {
            let joined = lines.joined(separator: "\n")
            return joined.range(of: #"(?i)\b\d+(?:\.\d+)?\s*(?:kb|mb|gb|bytes?)\b"#, options: .regularExpression) != nil
                && joined.range(of: #"(?i)\.(?:pdf|docx?|xlsx?|pptx?|zip|rar|7z|csv|txt|md|dmg|pkg|mp4|mov|mp3|wav)\b"#, options: .regularExpression) != nil
        }

        func looksLikeLinkCardFooter(_ lines: [String]) -> Bool {
            guard lines.count >= 2, let last = lines.last?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !last.isEmpty, last.count <= 28 else { return false }
            let lower = last.lowercased()
            let platforms = [
                "小红书", "微信公众号", "微信公众平台", "哔哩哔哩", "bilibili", "知乎", "抖音", "微博",
                "github", "youtube", "掘金", "飞书", "notion", "figma", "即刻", "豆瓣", "美团", "大众点评",
                "链接", "文章", "小程序",
            ]
            if platforms.contains(where: { lower.contains($0) }) { return true }
            return lower.range(of: #"^[a-z0-9-]+(?:\.[a-z0-9-]+)+$"#, options: .regularExpression) != nil
        }

        // Pass 1: filter non-bubble media, stickers, and structural screenshots BEFORE computing `peerColumnLeftPt`
        // so an unaligned sticker/screenshot can never poison the peer-column alignment baseline.
        var surviving: [(bubble: WorkingBubble, body: String)] = []
        var droppedMediaBoxes: [(boxL: Int, boxR: Int, boxT: Int, boxB: Int)] = []
        surviving.reserveCapacity(working.count)
        for b in working {
            let isCompactCard = !b.isGreen && (
                looksLikeForwardCard(b.lines)
                || looksLikeFileAttachmentCard(b.lines)
                || ((b.container?.isCardSized ?? false)
                    && (b.container?.hasRightAccent == true || looksLikeLinkCardFooter(b.lines)))
            )
            let body = Self.joinBubbleLines(
                lines: b.lines,
                lineBoxes: b.lineBoxes,
                paneWidth: paneWidth,
                logicalWindowWidthPt: logicalWidthPt,
                containerWidthPt: b.container?.widthPt,
                preserveLineBreaks: isCompactCard
            )
            guard !body.isEmpty,
                  !TextSanitizer.isSystemOrStickerNoise(body),
                  !(body.contains("撤回了一条消息") && body.hasSuffix("重新编辑")),
                  OCRQuality.accepts(body) else {
                continue
            }

            if let rgba, let c = b.container, !b.isGreen {
                let firstLocalYTop = (b.yTop - Double(rgba.area.minY)) / max(1e-6, Double(rgba.area.height))
                let firstTextTopPx = max(0, min(rgba.height - 1, Int((1.0 - firstLocalYTop) * Double(rgba.height))))
                let topGraphicOffsetPt = Double(firstTextTopPx - c.boxT) / max(1.0, c.displayScale)
                let sortedHeights = b.lineHeightsPt.sorted()
                let medianLinePt = sortedHeights.isEmpty ? b.maxLinePt : sortedHeights[sortedHeights.count / 2]
                let avgConf = b.confidences.isEmpty ? Float(1.0) : (b.confidences.reduce(0, +) / Float(b.confidences.count))
                let isLegitCompactCard = c.isCardSized && (c.hasRightAccent || looksLikeForwardCard(b.lines))
                let hasTallGlyphs = body.unicodeScalars.contains { s in
                    s.value >= 0x2E80 || CharacterSet.uppercaseLetters.contains(s)
                }

                if !c.isTopClipped && c.heightPt >= 85.0 && topGraphicOffsetPt >= 38.0 {
                    skippedMediaBands.insert(Int((b.yBottom * 12.0).rounded()))
                    droppedMediaBoxes.append((c.boxL, c.boxR, c.boxT, c.boxB))
                    continue
                }
                if !c.isTopClipped && rgba.hasTopLeftChromeAboveText(container: c, firstTextTopPx: firstTextTopPx) {
                    skippedMediaBands.insert(Int((b.yBottom * 12.0).rounded()))
                    droppedMediaBoxes.append((c.boxL, c.boxR, c.boxT, c.boxB))
                    continue
                }
                if c.hasNestedNeutralZone || c.hasInteriorGreen || c.hasInteriorHDivider || c.hasInteriorVLine {
                    skippedMediaBands.insert(Int((b.yBottom * 12.0).rounded()))
                    droppedMediaBoxes.append((c.boxL, c.boxR, c.boxT, c.boxB))
                    continue
                }
                if c.hasInteriorLeftColor && !isLegitCompactCard
                    && (b.maxLinePt <= 12.6 || (refBodyLinePt >= 16.0 && medianLinePt <= refBodyLinePt * 0.74))
                {
                    skippedMediaBands.insert(Int((b.yBottom * 12.0).rounded()))
                    droppedMediaBoxes.append((c.boxL, c.boxR, c.boxT, c.boxB))
                    continue
                }
                if !isLegitCompactCard && ((c.heightPt >= 110.0 && !c.isTopClipped && !c.isBotClipped) || c.heightPt >= 130.0) {
                    let isAbsoluteSmallPrint = b.maxLinePt <= 12.6
                    let isRelativeSmallPrint = refBodyLinePt >= 16.0
                        && medianLinePt <= refBodyLinePt * 0.74
                        && !(c.isCardSized && b.maxLinePt >= refBodyLinePt * 0.76)
                    let isBlurryMultiLineScreenshot = b.lines.count >= 4 && avgConf <= 0.58
                        && medianLinePt <= max(14.0, refBodyLinePt * 0.78)
                    if isAbsoluteSmallPrint || isRelativeSmallPrint || isBlurryMultiLineScreenshot {
                        skippedMediaBands.insert(Int((b.yBottom * 12.0).rounded()))
                        droppedMediaBoxes.append((c.boxL, c.boxR, c.boxT, c.boxB))
                        continue
                    }
                }
                if !b.isQuoteChip && !isLegitCompactCard && hasTallGlyphs
                    && refBodyLinePt >= 16.0 && b.maxLinePt < refBodyLinePt * 0.68
                {
                    skippedMediaBands.insert(Int((b.yBottom * 12.0).rounded()))
                    droppedMediaBoxes.append((c.boxL, c.boxR, c.boxT, c.boxB))
                    continue
                }
            }
            surviving.append((b, body))
        }

        // Pass 2: compute median peer-gutter column from verified surviving peer bubbles (52..95pt) and drop
        // indented inner bubbles (>= +18pt past the peer column) inside same-theme peer screenshots.
        let peerColumnLeftPt: Double? = {
            guard hasSurfaceInfo else { return nil }
            var lefts = surviving.compactMap { item -> Double? in
                let b = item.bubble
                guard b.side == .peer, !b.isGreen, !b.isQuoteChip, let c = b.container else { return nil }
                let lp = Double(c.boxL) / max(1.0, c.displayScale)
                return (lp >= 52.0 && lp <= 95.0) ? lp : nil
            }
            guard !lefts.isEmpty else { return nil }
            lefts.sort()
            return lefts[lefts.count / 2]
        }()

        // Run Pass 2's indented-screenshot filter BEFORE inferring group membership so a group-chat
        // screenshot posted inside a 1-on-1 DM can NEVER flip the DM into `inferredIsGroup = true`!
        var filteredSurviving: [(bubble: WorkingBubble, body: String)] = []
        filteredSurviving.reserveCapacity(surviving.count)
        for item in surviving {
            let b = item.bubble
            if let c = b.container, b.side == .peer, !b.isGreen, !b.isQuoteChip, let colL = peerColumnLeftPt {
                let boxLeftPt = Double(c.boxL) / max(1.0, c.displayScale)
                if boxLeftPt >= colL + 18.0 {
                    skippedMediaBands.insert(Int((b.yBottom * 12.0).rounded()))
                    droppedMediaBoxes.append((c.boxL, c.boxR, c.boxT, c.boxB))
                    continue
                }
            }
            filteredSurviving.append(item)
        }

        // Infer group membership even when a long group header truncated "(N)" off the right edge:
        // macOS WeChat ONLY renders canvas sender nicknames above peer bubbles in group chats.
        // Require >= 2 distinct labeled peer bubbles AFTER screenshot filtering so DMs stay immune.
        let matchedPeerSenderCount = filteredSurviving.filter { $0.bubble.side == .peer && !($0.bubble.senderLabel ?? "").isEmpty }.count
        let inferredIsGroup = !isGroup && hasSurfaceInfo && matchedPeerSenderCount >= 2
        let effectiveIsGroup = isGroup || inferredIsGroup
        if effectiveIsGroup {
            excludedYRanges.append(contentsOf: senderExcludedYRanges)
        }

        var occupiedBoxes: [(boxL: Int, boxR: Int, boxT: Int, boxB: Int)] = []
        var positionedBubbles: [(sortY: Double, bubble: CapturedBubble)] = []
        positionedBubbles.reserveCapacity(filteredSurviving.count)

        for item in filteredSurviving {
            let b = item.bubble
            let body = item.body

            let winRect: CGRect?
            if let rgba, let c = b.container {
                occupiedBoxes.append((c.boxL, c.boxR, c.boxT, c.boxB))
                winRect = rgba.windowNormalizedRect(boxL: c.boxL, boxR: c.boxR, boxT: c.boxT, boxB: c.boxB)
            } else {
                winRect = nil
            }

            let inlineURL = TextSanitizer.extractFirstURL(from: body)
            let isLinkCard: Bool = {
                guard !b.isGreen, let c = b.container, c.isCardSized else { return false }
                guard inlineURL == nil else { return false }
                guard !looksLikeForwardCard(b.lines) else { return false }
                guard !looksLikeFileAttachmentCard(b.lines) else { return false }
                return c.hasRightAccent || looksLikeLinkCardFooter(b.lines)
            }()

            let sortY = winRect.map { Double($0.minY) } ?? (1.0 - b.yTop)
            let bubble = CapturedBubble(
                side: b.side,
                senderLabel: effectiveIsGroup ? b.senderLabel : nil,
                text: body,
                timeLabel: b.timeLabel,
                isGreen: b.isGreen,
                isTopClipped: b.yTop >= topClipThreshold || b.anyTopClipped || (b.container?.isTopClipped ?? false),
                isBottomClipped: b.yBottom <= bottomClipThreshold || b.anyBotClipped || (b.container?.isBotClipped ?? false),
                kind: isLinkCard ? .linkCard : .text,
                sharedURL: inlineURL,
                windowNormalizedRect: winRect
            )
            positionedBubbles.append((sortY: sortY, bubble: bubble))
        }

        // Pass 3 (Plan A): detect non-text image / photo / screenshot bubbles when requested (explicit copy only).
        var mediaItems: [MediaItemContext] = []
        if detectMediaRegions, let rgba {
            let detected = rgba.detectMediaRegions(
                occupiedBoxes: occupiedBoxes,
                excludedYRanges: excludedYRanges,
                droppedMediaBoxes: droppedMediaBoxes
            )
            let maxMediaSenderGapPt = max(38.0, refBodyLinePt * 1.65)
            for region in detected {
                // Inherit the nearest time divider visually above this image bubble (higher Vision Y).
                let timeLbl = timeDividerEvents
                    .filter { $0.yNorm >= region.visionYTop - 0.005 }
                    .min(by: { $0.yNorm < $1.yNorm })?.label
                // In group chats, inherit a horizontally aligned canvas sender label directly above a peer image bubble.
                let senderLbl: String?
                if effectiveIsGroup && region.side == .peer {
                    let regionLeftPt = Double(region.boxL) / max(1.0, rgba.displayScale)
                    senderLbl = canvasSenderEvents
                        .filter {
                            let gapPt = ($0.yNorm - region.visionYTop) * logicalHeightPt
                            return gapPt >= -6.0 && gapPt <= maxMediaSenderGapPt && abs($0.xLeftPt - regionLeftPt) <= 38.0
                        }
                        .min(by: { $0.yNorm < $1.yNorm })?.label
                } else {
                    senderLbl = nil
                }
                mediaItems.append(MediaItemContext(region: region, timeLabel: timeLbl, senderLabel: senderLbl))
            }
        }

        return BuildBubblesDiagnostics(
            positionedBubbles: positionedBubbles,
            skippedMediaCount: skippedMediaBands.count,
            mediaItems: mediaItems,
            inferredIsGroup: inferredIsGroup
        )
    }
}
