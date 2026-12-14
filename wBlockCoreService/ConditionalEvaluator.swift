//
//  ConditionalEvaluator.swift
//  wBlockCoreService
//
//  Evaluates !#if / !#else / !#endif conditional blocks in filter list content.
//
//  Algorithm derived from AdGuard FiltersDownloader resolveConditions +
//  resolveExpression (https://github.com/AdguardTeam/FiltersDownloader).
//

import Foundation

/// Resolve nested filter conditions before fetching any included lists.
public enum ConditionalEvaluator {
    static func evaluate(_ content: String) -> [String] {
        var lines: [String] = []
        RuleText.forEachLine(content, emptyLines: .keptPerScalar) { lines.append(String($0)) }
        return evaluate(lines: lines)
    }

    /// Pair directives once. A missing end leaves the opener and its else
    /// as orphans, so their contents still pass through. Only evaluate
    /// conditions in the selected branch, even for deeply nested lists.
    public static func evaluate(lines: [String]) -> [String] {
        var open: [(start: Int, alternative: Int?)] = []
        var jumps: [Int: Int] = [:]
        for (i, line) in lines.enumerated() {
            let trimmed = RuleText.trimmed(line, newlines: true)
            if trimmed == "!#if" || trimmed.hasPrefix("!#if ") {
                open.append((i, nil))
            } else if trimmed.hasPrefix("!#else") {
                if !open.isEmpty, open.last?.alternative == nil { open[open.count - 1].alternative = i }
            } else if trimmed.hasPrefix("!#endif") {
                if let block = open.popLast() {
                    jumps[block.start] = (block.alternative ?? i) + 1
                    if let alternative = block.alternative { jumps[alternative] = i + 1 }
                }
            } else {
                continue
            }
            jumps[i] = i + 1
        }
        guard !jumps.isEmpty else { return lines }

        var result: [String] = []
        var i = 0
        while i < lines.count {
            guard let next = jumps[i] else {
                result.append(lines[i])
                i += 1
                continue
            }
            // A matched opener skips to its false branch. A matched else
            // skips to the end. All other directives consume just one line.
            if next > i + 1, evaluateCondition(lines[i].trimmingCharacters(in: .whitespacesAndNewlines)) {
                i += 1
            } else {
                i = next
            }
        }
        return result
    }

    private static let maxConditionLength = 4096
    private static let maxExpressionDepth = 64

    /// Strips the `!#if ` prefix and delegates to `evaluateExpression(_:depth:)`.
    private static func evaluateCondition(_ ifLine: String) -> Bool {
        let prefix = "!#if "
        guard ifLine.hasPrefix(prefix) else { return false }
        let expression = String(ifLine.dropFirst(prefix.count))
            .trimmingCharacters(in: .whitespaces)
        guard !expression.isEmpty, expression.utf8.count <= maxConditionLength else { return false }
        return evaluateExpression(expression, depth: 0)
    }

    /// Recursively evaluates a boolean expression.
    ///
    /// Precedence (lowest to highest): `||`, `&&`, `!`, parentheses.
    /// Parentheses are resolved first by substituting the innermost group, then recursing.
    private static func evaluateExpression(_ raw: String, depth: Int) -> Bool {
        let expr = raw.trimmingCharacters(in: .whitespaces)
        guard !expr.isEmpty, depth < maxExpressionDepth else { return false }

        // Step 1: Resolve innermost parenthesized group first (highest precedence)
        if let openIdx = expr.lastIndex(of: "("),
           let afterOpen = expr.index(openIdx, offsetBy: 1, limitedBy: expr.endIndex),
           let closeIdx = expr[afterOpen...].firstIndex(of: ")") {
            let inner = String(expr[afterOpen..<closeIdx])
            let innerResult = evaluateExpression(inner, depth: depth + 1)
            let before = expr[..<openIdx]
            let after = expr[expr.index(after: closeIdx)...]
            let rebuilt = before + (innerResult ? "true" : "false") + after
            return evaluateExpression(String(rebuilt), depth: depth + 1)
        }

        // Step 2: OR has lowest precedence — split on first occurrence
        if let orRange = expr.range(of: "||") {
            let left = String(expr[..<orRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let right = String(expr[orRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            return evaluateExpression(left, depth: depth + 1) || evaluateExpression(right, depth: depth + 1)
        }

        // Step 3: AND
        if let andRange = expr.range(of: "&&") {
            let left = String(expr[..<andRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let right = String(expr[andRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            return evaluateExpression(left, depth: depth + 1) && evaluateExpression(right, depth: depth + 1)
        }

        // Step 4: NOT — only recognised at position 0
        if expr.hasPrefix("!") {
            let operand = String(expr.dropFirst()).trimmingCharacters(in: .whitespaces)
            return !evaluateExpression(operand, depth: depth + 1)
        }

        // wbe supports both AdGuard and uBO syntax. Unknown flags are false.
        switch expr {
        case "true", "adguard", "adguard_ext_safari", "env_safari", "ext_ublock": return true
        #if os(iOS)
        case "env_mobile": return true
        #endif
        default: return false
        }
    }
}
