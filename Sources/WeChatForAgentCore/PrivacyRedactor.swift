import Foundation

/// Deterministic local PII & API-key redactor that preserves entity co-reference via stable placeholders.
public final class PrivacyRedactor: Sendable {
    private static let jwtRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{10,}(?![A-Za-z0-9_-])"#
    )
    private static let bearerRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(Bearer[\t ]+)([A-Za-z0-9._~+/=-]{16,})(?![A-Za-z0-9._~+/=-])"#
    )
    private static let urlQuerySecretRegex = try! NSRegularExpression(
        pattern: #"(?i)([?&](?:api[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|auth[_-]?token|token|secret|client[_-]?secret|signature|sig|password|passwd|pwd)=)([^&\s#"'<>\[\]()（）,;|]{8,})"#
    )
    private static let apiKeyRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])(?:sk-proj-[A-Za-z0-9_-]{16,}|sk-ant-[A-Za-z0-9_-]{16,}|sk-(?:live|test|)[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|(?:AKIA|ASIA)[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{30,}|lin_api_[A-Za-z0-9]{20,}|sbp_[A-Za-z0-9]{20,}|xox[baprs]-[A-Za-z0-9-]{16,})(?![A-Za-z0-9_-])"#
    )
    private static let emailRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,253}\.[A-Za-z]{2,12}(?![A-Za-z0-9_%+-]|\.[A-Za-z0-9])"#
    )
    private static let chinaPhoneRegex = try! NSRegularExpression(
        pattern: #"(?<![\d+])(?:(?:\+|00)?86[\s-]?)?1[3-9]\d(?:[\s-]?\d{4}){2}(?!\d)"#
    )
    private static let internationalPhoneRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9+])\+(?:[1-9]\d{7,14}|[1-9]\d{0,2}[\s-]?(?:\(\d{2,4}\)[\s-]?|\d{2,4}[\s-])(?:\d[\s-]?){5,11}\d)(?!\d)"#
    )
    private static let chinaIDCardRegex = try! NSRegularExpression(
        pattern: #"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)"#
    )
    private static let digitRunRegex = try! NSRegularExpression(
        pattern: #"(?<!\d)\d(?:[ -]?\d){15,}(?!\d)"#
    )
    private static let placeholderRegex = try! NSRegularExpression(
        pattern: #"\[([A-Z_]+)_(\d+)\]"#
    )

    public init() {}

    /// Scans messages and optional title for existing `[CATEGORY_N]` placeholders and returns
    /// the highest index `N` per category so subsequent incremental redactions never collide.
    public static func maxPlaceholderIndices(in messages: [ChatMessage], title: String = "") -> [String: Int] {
        var maxByCategory: [String: Int] = [:]
        func scan(_ text: String) {
            guard text.contains("[") else { return }
            let ns = text as NSString
            let matches = placeholderRegex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
            for m in matches where m.numberOfRanges >= 3 {
                let cat = ns.substring(with: m.range(at: 1))
                if let n = Int(ns.substring(with: m.range(at: 2))) {
                    maxByCategory[cat] = max(maxByCategory[cat, default: 0], n)
                }
            }
        }
        scan(title)
        for msg in messages where !msg.isGapMarker {
            scan(msg.sender)
            scan(msg.text)
            if let q = msg.quoteText { scan(q) }
            if let u = msg.sharedURL { scan(u) }
        }
        return maxByCategory
    }

    public func redact(_ draft: ChatSessionDraft, options: RedactionOptions) -> (ChatSessionDraft, RedactionStats) {
        redact(draft, options: options, startingCounters: [:])
    }

    public func redact(
        _ draft: ChatSessionDraft,
        options: RedactionOptions,
        startingCounters: [String: Int]
    ) -> (ChatSessionDraft, RedactionStats) {
        var maps: [String: [String: String]] = [:]
        var counters = startingCounters
        return redact(draft, options: options, maps: &maps, counters: &counters)
    }

    /// Redacts a single string with a fresh placeholder table.
    public func redactText(_ input: String, options: RedactionOptions) -> (String, RedactionStats) {
        guard options.enabled else { return (input, RedactionStats()) }
        var maps: [String: [String: String]] = [:]
        var counters: [String: Int] = [:]
        var stats = RedactionStats()
        let out = redactString(input, options: options, maps: &maps, counters: &counters, stats: &stats)
        return (out, stats)
    }

    /// Redacts two drafts in one shared co-reference pass (e.g. unredacted existing archive + incoming batch).
    public func redactPair(
        first: ChatSessionDraft,
        second: ChatSessionDraft,
        options: RedactionOptions,
        startingCounters: [String: Int] = [:]
    ) -> (first: ChatSessionDraft, second: ChatSessionDraft, firstStats: RedactionStats, secondStats: RedactionStats) {
        guard options.enabled else {
            return (first, second, RedactionStats(), RedactionStats())
        }
        var maps: [String: [String: String]] = [:]
        var counters = startingCounters
        let (r1, s1) = redact(first, options: options, maps: &maps, counters: &counters)
        let (r2, s2) = redact(second, options: options, maps: &maps, counters: &counters)
        return (r1, r2, s1, s2)
    }

    private func redact(
        _ draft: ChatSessionDraft,
        options: RedactionOptions,
        maps: inout [String: [String: String]],
        counters: inout [String: Int]
    ) -> (ChatSessionDraft, RedactionStats) {
        guard options.enabled else { return (draft, RedactionStats()) }

        var stats = RedactionStats()
        var updated = draft
        updated.title = redactString(draft.title, options: options, maps: &maps, counters: &counters, stats: &stats)
        updated.messages = draft.messages.map { msg in
            var copy = msg
            if !copy.isGapMarker {
                if copy.sender != "我" {
                    copy.sender = redactString(copy.sender, options: options, maps: &maps, counters: &counters, stats: &stats)
                }
                copy.text = redactString(copy.text, options: options, maps: &maps, counters: &counters, stats: &stats)
                if let q = copy.quoteText {
                    copy.quoteText = redactString(q, options: options, maps: &maps, counters: &counters, stats: &stats)
                }
                if let u = copy.sharedURL {
                    copy.sharedURL = redactString(u, options: options, maps: &maps, counters: &counters, stats: &stats)
                }
            }
            return copy
        }
        return (updated, stats)
    }

    private func redactString(
        _ input: String,
        options: RedactionOptions,
        maps: inout [String: [String: String]],
        counters: inout [String: Int],
        stats: inout RedactionStats
    ) -> String {
        func placeholder(category: String, key: String, increment: () -> Void) -> String {
            var table = maps[category] ?? [:]
            if let existing = table[key] {
                return existing
            }
            let nextNumber = counters[category, default: 0] + 1
            counters[category] = nextNumber
            let next = "[\(category)_\(nextNumber)]"
            table[key] = next
            maps[category] = table
            increment()
            return next
        }

        var out = input
        if options.redactAPIKeys {
            out = replaceMatches(in: out, regex: Self.jwtRegex) { raw in
                placeholder(category: "API_KEY", key: raw) { stats.apiKeys += 1 }
            }
            out = replaceMatches(in: out, regex: Self.apiKeyRegex) { raw in
                placeholder(category: "API_KEY", key: raw) { stats.apiKeys += 1 }
            }
            out = replaceGroupMatches(in: out, regex: Self.bearerRegex, groupIndex: 2) { secret in
                placeholder(category: "API_KEY", key: secret) { stats.apiKeys += 1 }
            }
            out = replaceGroupMatches(in: out, regex: Self.urlQuerySecretRegex, groupIndex: 2) { secret in
                placeholder(category: "API_KEY", key: secret) { stats.apiKeys += 1 }
            }
        }
        if options.redactEmail {
            out = replaceMatches(in: out, regex: Self.emailRegex) { raw in
                placeholder(category: "EMAIL", key: raw.lowercased()) { stats.emails += 1 }
            }
        }
        if options.redactIDCard {
            out = replaceMatches(in: out, regex: Self.chinaIDCardRegex) { raw in
                guard Self.isValidChinaIDCard(raw) else { return nil }
                return placeholder(category: "ID_CARD", key: raw.uppercased()) { stats.idCards += 1 }
            }
        }
        if options.redactPhone {
            out = replaceMatches(in: out, regex: Self.chinaPhoneRegex) { raw in
                let digits = raw.filter(\.isNumber)
                let canonical: String
                if digits.hasPrefix("0086") && digits.count == 15 {
                    canonical = String(digits.dropFirst(4))
                } else if digits.hasPrefix("86") && digits.count == 13 {
                    canonical = String(digits.dropFirst(2))
                } else {
                    canonical = digits
                }
                guard canonical.count == 11 else { return nil }
                return placeholder(category: "PHONE", key: canonical) { stats.phones += 1 }
            }
            out = replaceMatches(in: out, regex: Self.internationalPhoneRegex) { raw in
                let digits = raw.filter(\.isNumber)
                guard (8...15).contains(digits.count) else { return nil }
                return placeholder(category: "PHONE", key: "+\(digits)") { stats.phones += 1 }
            }
        }
        if options.redactBankCard {
            out = redactBankCards(in: out) { digits in
                placeholder(category: "BANK_CARD", key: digits) { stats.bankCards += 1 }
            }
        }
        return out
    }

    /// Scans digit runs (with single space/dash separators) and slides across separator-delimited
    /// token boundaries on Luhn failure so numbers like `2026 4111 1111 1111 1111` never mask a real card.
    private func redactBankCards(in text: String, placeholder: (String) -> String) -> String {
        let ns = text as NSString
        let matches = Self.digitRunRegex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var planned: [(Range<String.Index>, String)] = []

        for match in matches {
            guard let runRange = Range(match.range, in: text) else { continue }
            let runStr = String(text[runRange])
            let fullDigits = runStr.filter(\.isNumber)

            if (16...19).contains(fullDigits.count), Self.passesLuhn(fullDigits) {
                planned.append((runRange, placeholder(fullDigits)))
                continue
            }

            // Split the run into contiguous digit groups separated by spaces or dashes.
            var groups: [(range: Range<String.Index>, digits: String)] = []
            var idx = runRange.lowerBound
            while idx < runRange.upperBound {
                if text[idx].isNumber {
                    let start = idx
                    var digits = ""
                    while idx < runRange.upperBound && text[idx].isNumber {
                        digits.append(text[idx])
                        idx = text.index(after: idx)
                    }
                    groups.append((start..<idx, digits))
                } else {
                    idx = text.index(after: idx)
                }
            }
            guard groups.count >= 2 else { continue }

            var startGroup = 0
            while startGroup < groups.count {
                var accDigits = ""
                var bestMatch: (endGroup: Int, digits: String)? = nil
                for endGroup in startGroup..<groups.count {
                    accDigits += groups[endGroup].digits
                    if accDigits.count > 19 { break }
                    if (16...19).contains(accDigits.count), Self.passesLuhn(accDigits) {
                        bestMatch = (endGroup, accDigits)
                    }
                }
                if let found = bestMatch {
                    let sliceRange = groups[startGroup].range.lowerBound..<groups[found.endGroup].range.upperBound
                    planned.append((sliceRange, placeholder(found.digits)))
                    startGroup = found.endGroup + 1
                } else {
                    startGroup += 1
                }
            }
        }

        guard !planned.isEmpty else { return text }
        var result = text
        for (swiftRange, replacement) in planned.reversed() {
            result.replaceSubrange(swiftRange, with: replacement)
        }
        return result
    }

    private func replaceMatches(
        in text: String,
        regex: NSRegularExpression,
        transform: (String) -> String?
    ) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        // Evaluate placeholders left-to-right so numbering is strictly ascending ([PHONE_1] before [PHONE_2]).
        var planned: [(Range<String.Index>, String)] = []
        for match in matches {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            let raw = String(text[swiftRange])
            if let replacement = transform(raw) {
                planned.append((swiftRange, replacement))
            }
        }
        guard !planned.isEmpty else { return text }

        var result = text
        for (swiftRange, replacement) in planned.reversed() {
            result.replaceSubrange(swiftRange, with: replacement)
        }
        return result
    }

    private func replaceGroupMatches(
        in text: String,
        regex: NSRegularExpression,
        groupIndex: Int,
        transform: (String) -> String?
    ) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var planned: [(Range<String.Index>, String)] = []
        for match in matches where match.numberOfRanges > groupIndex {
            let groupNSRange = match.range(at: groupIndex)
            guard groupNSRange.location != NSNotFound,
                  let swiftRange = Range(groupNSRange, in: text) else { continue }
            let raw = String(text[swiftRange])
            if let replacement = transform(raw) {
                planned.append((swiftRange, replacement))
            }
        }
        guard !planned.isEmpty else { return text }

        var result = text
        for (swiftRange, replacement) in planned.reversed() {
            result.replaceSubrange(swiftRange, with: replacement)
        }
        return result
    }

    /// Standard GB 11643-1999 checksum for 18-digit Chinese Resident ID cards.
    static func isValidChinaIDCard(_ raw: String) -> Bool {
        let chars = Array(raw.uppercased())
        guard chars.count == 18 else { return false }
        let weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
        let checkTable: [Character] = ["1", "0", "X", "9", "8", "7", "6", "5", "4", "3", "2"]
        var sum = 0
        for i in 0..<17 {
            guard let digit = chars[i].wholeNumberValue else { return false }
            sum += digit * weights[i]
        }
        return checkTable[sum % 11] == chars[17]
    }

    static func passesLuhn(_ digits: String) -> Bool {
        var sum = 0
        let reversed = digits.reversed().compactMap(\.wholeNumberValue)
        guard reversed.count == digits.count else { return false }
        for (idx, digit) in reversed.enumerated() {
            if idx % 2 == 1 {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
        }
        return sum > 0 && sum % 10 == 0
    }
}
