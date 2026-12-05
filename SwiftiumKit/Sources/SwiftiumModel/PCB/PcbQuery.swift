/// A PCB rule-scope query (Rules6 `SCOPE1EXPRESSION`/`SCOPE2EXPRESSION`) parsed. The text stays the
/// source of truth: parsing never rewrites it, and every range is a UTF-16 offset range into `text`.
public struct PcbQuery: Sendable, Equatable {
    public let text: String
    public let tokens: [Token]
    /// The expression tree; nil when the text has a syntax error.
    public let root: Node?
    public let diagnostics: [Diagnostic]

    public struct Token: Sendable, Equatable, Codable {
        public enum Kind: String, Sendable, Codable {
            /// `reserved`: And, Or, Xor, Not, Div, Mod, Like, Between, True, False in any letter case.
            case identifier, reserved, number, string, symbol, invalid
        }
        public var kind: Kind
        public var range: Range<Int>
        /// The original spelling, quotes included for a string.
        public var text: String
    }

    public enum Operator: String, Sendable, Codable {
        case not, and, or, xor, div, mod, like
        case plus = "+", minus = "-", times = "*", divide = "/", power = "^", andAlso = "&&", orElse = "||"
        case equal = "=", notEqual = "<>", less = "<", greater = ">", lessOrEqual = "<=", greaterOrEqual = ">="
    }

    public struct Node: Sendable, Equatable, Codable {
        public var range: Range<Int>
        public var kind: Kind

        public indirect enum Kind: Sendable, Equatable, Codable {
            case number(value: Double)
            case string(value: String)
            case boolean(value: Bool)
            /// A bare keyword such as `IsPad` or `Width`, spelled as written.
            case identifier(name: String)
            case call(name: String, arguments: [Node])
            case unary(op: Operator, operand: Node)
            /// Arithmetic and logical operators (And, Or, `&&`, `||`, `+`, …).
            case binary(op: Operator, lhs: Node, rhs: Node)
            /// `=`, `<>`, `<`, `>`, `<=`, `>=` and Like.
            case comparison(op: Operator, lhs: Node, rhs: Node)
            case between(value: Node, low: Node, high: Node)
            /// A parenthesized expression; the range includes the parentheses.
            case group(inner: Node)
        }
    }

    public struct Diagnostic: Sendable, Equatable, Codable {
        public enum Kind: String, Sendable, Codable { case syntax, unknownKeyword }
        public var kind: Kind
        public var range: Range<Int>
        public var message: String
    }

    /// One operand of the root's logical chain and the operator joining it to the next (nil for the last).
    public struct Term: Sendable, Equatable, Codable {
        public var range: Range<Int>
        public var joiner: Operator?
    }

    public static func parse(_ text: String) -> PcbQuery {
        let units = Array(text.utf16)
        let tokens = lex(units)
        var diagnostics = tokens.filter { $0.kind == .invalid }.map {
            Diagnostic(kind: .syntax, range: $0.range, message: $0.text.hasPrefix("'") ? "Unterminated string" : "Unexpected character \($0.text)")
        }
        var root: Node?
        var parser = Parser(tokens: tokens, end: units.count)
        // Parenthesis groups still open at a token, counted from the text start.
        func depth(before k: Int) -> Int {
            tokens[..<k].reduce(0) { $0 + ($1.kind == .symbol ? ($1.text == "(" ? 1 : $1.text == ")" ? -1 : 0) : 0) }
        }
        // Parses from the parser's index; inside open groups a closing ) ends the segment (the caller resumes after it).
        func run(open: Int) throws(Diagnostic) -> Node? {
            let node = try parser.lowLogic()
            var closed = false
            for _ in 0..<open where parser.take(")") != nil { closed = true }
            if !closed, let extra = parser.peek { throw Diagnostic(kind: .syntax, range: extra.range, message: "Unexpected \(extra.text)") }
            return closed ? nil : node
        }
        var from: Int?
        if diagnostics.isEmpty {
            do throws(Diagnostic) { root = try run(open: 0) } catch {
                // A length suffix (`25mm`) is editor input: say what ending the term makes of it, or why it cannot.
                var error = error
                if let i = tokens.firstIndex(where: { $0.range == error.range }), i > 0, tokens[i - 1].kind == .number,
                   lengthSuffixes[tokens[i].text.lowercased()] != nil {
                    let normalized = normalizingLengthSuffixes(text)
                    if let problem = normalized.diagnostic { error = problem }
                    else if normalized.text != text { error.message = "Unit \(tokens[i].text) is editor input: ending the term saves \(normalized.text)" }
                }
                diagnostics.append(error)
                from = tokens.firstIndex { $0.range.lowerBound >= error.range.lowerBound }
            }
        } else {
            // Lexical errors are already listed: look for the later terms that fail too.
            from = tokens.firstIndex { $0.kind == .invalid }
        }
        // Recovery: resume after the next And/Or joiner past the error, so the box lists every term that fails.
        // ponytail: no tree is built for the rest; the first error stays the one callers use.
        while let i = from, let joiner = tokens[i...].firstIndex(where: { [.symbol, .reserved].contains($0.kind) && ["and", "or"].contains($0.text.lowercased()) }) {
            parser.index = joiner + 1
            from = nil
            do throws(Diagnostic) { if try run(open: depth(before: joiner + 1)) == nil { from = parser.index } } catch {
                // An invalid token already has its lexical diagnostic.
                if !tokens.contains(where: { $0.kind == .invalid && $0.range == error.range }) { diagnostics.append(error) }
                from = tokens.firstIndex { $0.range.lowerBound >= error.range.lowerBound }.map { max($0, joiner + 1) }
            }
        }
        root.map { unknownKeywords($0, into: &diagnostics) }
        return PcbQuery(text: text, tokens: tokens, root: root, diagnostics: diagnostics)
    }

    /// `'name'` for generated text, or nil when the name holds an apostrophe: its escape is unestablished.
    public static func literal(_ name: String) -> String? { name.contains("'") ? nil : "'\(name)'" }

    /// The root's operands when it is an And, Or, `&&` or `||` chain, flattening only that one operator (so `A and B or C`
    /// gives `[A and B]`, `[C]`); otherwise the whole root as one term. Empty when the text does not parse.
    public func terms() -> [Term] {
        guard let root else { return [] }
        guard case .binary(let op, _, _) = root.kind, [.and, .or, .andAlso, .orElse].contains(op) else {
            return [Term(range: root.range, joiner: nil)]
        }
        var operands: [Node] = []
        func flatten(_ node: Node) {
            if case .binary(op, let lhs, let rhs) = node.kind { flatten(lhs); flatten(rhs) } else { operands.append(node) }
        }
        flatten(root)
        return operands.enumerated().map { Term(range: $1.range, joiner: $0 < operands.count - 1 ? op : nil) }
    }

    public func text(in range: Range<Int>) -> String { String(decoding: Array(text.utf16)[range], as: UTF16.self) }

    /// The text with one range (a term or token) replaced; everything else is kept byte for byte.
    public func replacing(_ range: Range<Int>, with replacement: String) -> String {
        let units = Array(text.utf16)
        return String(decoding: units[..<range.lowerBound] + replacement.utf16 + units[range.upperBound...], as: UTF16.self)
    }

    /// In text order, with a stack rather than recursion: a long And/Or chain nests one level per link (DF-800).
    private static func unknownKeywords(_ root: Node, into diagnostics: inout [Diagnostic]) {
        var stack = [root]
        while let node = stack.popLast() {
            switch node.kind {
            case .number, .string, .boolean: break
            case .identifier(let name), .call(let name, _):
                if keyword(named: name) == nil {
                    let range = node.range.lowerBound..<node.range.lowerBound + name.utf16.count
                    diagnostics.append(Diagnostic(kind: .unknownKeyword, range: range, message: "Unknown keyword \(name)"))
                }
                if case .call(_, let arguments) = node.kind { stack += arguments.reversed() }
            case .unary(_, let operand), .group(let operand): stack.append(operand)
            case .binary(_, let lhs, let rhs), .comparison(_, let lhs, let rhs): stack += [rhs, lhs]
            case .between(let value, let low, let high): stack += [high, low, value]
            }
        }
    }
}

// MARK: - Length suffixes (editor input)

/// The unit suffixes the editor accepts after a number, with the documented conversion each becomes.
private let lengthSuffixes = ["mm": "AsMM", "mil": "AsMils"]

extension PcbQuery {
    /// Editor input only: does not establish suffixed length literals in Altium, so they are never saved. A number
    /// with an `mm` or `mil` suffix (any case, a space allowed) compared with a length keyword becomes the documented
    /// conversion of that keyword: `HoleDiameter = 25mm` → `AsMM(HoleDiameter) = 25`, `Width Between 5mil And 8mil` →
    /// `AsMils(Width) Between 5 And 8` (every bound in the one unit; a bare or other-unit bound is a diagnostic). Text without a suffix, or that does not parse without its suffixes, comes back
    /// unchanged with no diagnostic (the parser reports it); a suffix that cannot be rewritten (not compared with a length
    /// keyword, two units in one comparison) leaves the text unchanged with its diagnostic.
    public static func normalizingLengthSuffixes(_ text: String) -> (text: String, diagnostic: Diagnostic?) {
        let units = Array(text.utf16), tokens = lex(units)
        // Each suffixed number's range in the text without suffixes, with its conversion and its range (suffix included) here.
        var stripped: [UInt16] = [], last = 0
        var suffixed: [Range<Int>: (function: String, original: Range<Int>)] = [:]
        for (number, suffix) in zip(tokens, tokens.dropFirst()) where number.kind == .number && suffix.kind == .identifier {
            guard let function = lengthSuffixes[suffix.text.lowercased()] else { continue }
            stripped += units[last..<number.range.upperBound]
            suffixed[stripped.count - number.range.count..<stripped.count] = (function, number.range.lowerBound..<suffix.range.upperBound)
            last = suffix.range.upperBound
        }
        guard !suffixed.isEmpty else { return (text, nil) }
        stripped += units[last...]
        let plain = parse(String(decoding: stripped, as: UTF16.self))
        guard let root = plain.root else { return (text, nil) }

        var wraps: [(range: Range<Int>, function: String)] = [], used: Set<Range<Int>> = []
        func number(_ node: Node) -> Range<Int>? {
            switch node.kind {
            case .number: suffixed[node.range] != nil ? node.range : nil
            case .unary(.plus, let operand), .unary(.minus, let operand): number(operand)
            default: nil
            }
        }
        func visit(_ node: Node) {
            var operands: [Node] = []
            switch node.kind {
            case .number, .string, .boolean, .identifier: return
            case .call(_, let arguments): arguments.forEach(visit); return
            case .unary(_, let operand), .group(let operand): visit(operand); return
            case .binary(_, let lhs, let rhs): visit(lhs); visit(rhs); return
            case .comparison(_, let lhs, let rhs): operands = number(lhs) != nil ? [rhs, lhs] : [lhs, rhs]
            case .between(let value, let low, let high): operands = [value, low, high]
            }
            operands.forEach(visit)
            let numbers = operands.compactMap(number), functions = Set(numbers.map { suffixed[$0]!.function })
            // Every bound carries the one suffix: a bare bound follows the board's display unit, so a mix is not rewritten.
            guard let function = functions.first, functions.count == 1, numbers.count == operands.count - 1, number(operands[0]) == nil,
                  case .identifier(let name) = operands[0].kind, keyword(named: name)?.returns == "Length" else { return }
            wraps.append((operands[0].range, function))
            used.formUnion(numbers)
        }
        visit(root)
        if let unused = suffixed.filter({ !used.contains($0.key) }).min(by: { $0.value.original.lowerBound < $1.value.original.lowerBound }) {
            let unit = unused.value.function == "AsMM" ? "mm" : "mil"
            return (text, Diagnostic(kind: .syntax, range: unused.value.original,
                                     message: "Unit \(unit) needs a length keyword compared with the number in one unit, e.g. HoleDiameter = 0.25mm (saved as AsMM(HoleDiameter) = 0.25)"))
        }
        for wrap in wraps.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            stripped.insert(41, at: wrap.range.upperBound)
            stripped.insert(contentsOf: (wrap.function + "(").utf16, at: wrap.range.lowerBound)
        }
        return (String(decoding: stripped, as: UTF16.self), nil)
    }
}

// MARK: - Lexer and parser

private let reservedWords: Set<String> = ["and", "or", "xor", "not", "div", "mod", "like", "between", "true", "false"]

private extension UInt16 {
    var isDigit: Bool { (48...57).contains(self) }
    var isLetter: Bool { (65...90).contains(self) || (97...122).contains(self) || self == 95 }
}

extension PcbQuery {
    /// case-insensitive words, single-quoted strings with no escape, dot-decimal numbers with an optional
    /// exponent, and the symbolic operators. An unterminated string or stray character becomes one `invalid` token.
    static func lex(_ u: [UInt16]) -> [Token] {
        var tokens: [Token] = [], i = 0
        func token(_ kind: Token.Kind, _ start: Int) {
            tokens.append(Token(kind: kind, range: start..<i, text: String(decoding: u[start..<i], as: UTF16.self)))
        }
        while i < u.count {
            let start = i, c = u[i]
            if c == 32 || c == 9 || c == 10 || c == 13 { i += 1; continue }
            if c.isLetter {
                while i < u.count, u[i].isLetter || u[i].isDigit { i += 1 }
                let word = String(decoding: u[start..<i], as: UTF16.self).lowercased()
                token(reservedWords.contains(word) ? .reserved : .identifier, start)
            } else if c.isDigit || (c == 46 && i + 1 < u.count && u[i + 1].isDigit) {
                while i < u.count, u[i].isDigit { i += 1 }
                if i + 1 < u.count, u[i] == 46, u[i + 1].isDigit { i += 1; while i < u.count, u[i].isDigit { i += 1 } }
                if i < u.count, u[i] == 101 || u[i] == 69 {
                    let sign = i + 1 < u.count && (u[i + 1] == 43 || u[i + 1] == 45) ? 1 : 0
                    if i + 1 + sign < u.count, u[i + 1 + sign].isDigit {
                        i += 1 + sign
                        while i < u.count, u[i].isDigit { i += 1 }
                    }
                }
                token(.number, start)
            } else if c == 39 {
                i += 1
                while i < u.count, u[i] != 39 { i += 1 }
                if i < u.count { i += 1; token(.string, start) } else { token(.invalid, start) }
            } else {
                let pair = i + 1 < u.count ? String(decoding: u[i...i + 1], as: UTF16.self) : ""
                if ["&&", "||", "<>", "<=", ">="].contains(pair) { i += 2; token(.symbol, start); continue }
                i += 1
                token("()=<>+-*/^,".utf16.contains(c) ? .symbol : .invalid, start)
            }
        }
        return tokens
    }
}

/// Recursive descent over EBNF: `&&`/`||` lowest, then comparisons, then `+ - Or Xor`, then
/// `^ * / Div Mod And`, then unary Not/sign, then `Like` (tightest). Equal precedence associates left to right.
private struct Parser {
    typealias Op = PcbQuery.Operator
    typealias Node = PcbQuery.Node
    let tokens: [PcbQuery.Token]
    let end: Int
    var index = 0

    init(tokens: [PcbQuery.Token], end: Int) { self.tokens = tokens; self.end = end }

    var peek: PcbQuery.Token? { index < tokens.count ? tokens[index] : nil }

    mutating func take(_ ops: Set<Op>) -> Op? {
        guard let token = peek, token.kind == .symbol || token.kind == .reserved,
              let op = Op(rawValue: token.text.lowercased()), ops.contains(op) else { return nil }
        index += 1
        return op
    }

    mutating func take(_ text: String) -> PcbQuery.Token? {
        guard let token = peek, token.kind != .string, token.text.lowercased() == text else { return nil }
        index += 1
        return token
    }

    func error(_ message: String) -> PcbQuery.Diagnostic {
        PcbQuery.Diagnostic(kind: .syntax, range: peek?.range ?? end..<end, message: peek.map { "\(message), found \($0.text)" } ?? "\(message) at end")
    }

    mutating func lowLogic() throws(PcbQuery.Diagnostic) -> Node {
        var lhs = try comparison()
        while let op = take([.andAlso, .orElse]) { lhs = Self.binary(op, lhs, try comparison()) }
        return lhs
    }

    mutating func comparison() throws(PcbQuery.Diagnostic) -> Node {
        let lhs = try sum(allowAnd: true)
        if let op = take([.equal, .notEqual, .less, .greater, .lessOrEqual, .greaterOrEqual]) {
            let rhs = try sum(allowAnd: true)
            return Node(range: lhs.range.lowerBound..<rhs.range.upperBound, kind: .comparison(op: op, lhs: lhs, rhs: rhs))
        }
        guard take("between") != nil else { return lhs }
        let low = try sum(allowAnd: false)
        guard take([.and]) != nil else { throw error("Expected And in Between") }
        let high = try sum(allowAnd: false)
        return Node(range: lhs.range.lowerBound..<high.range.upperBound, kind: .between(value: lhs, low: low, high: high))
    }

    /// `allowAnd: false` is the EBNF's sumWithoutRangeAnd: the first bare And ends a Between bound.
    mutating func sum(allowAnd: Bool) throws(PcbQuery.Diagnostic) -> Node {
        var lhs = try product(allowAnd: allowAnd)
        while let op = take([.plus, .minus, .or, .xor]) { lhs = Self.binary(op, lhs, try product(allowAnd: allowAnd)) }
        return lhs
    }

    mutating func product(allowAnd: Bool) throws(PcbQuery.Diagnostic) -> Node {
        var lhs = try unary()
        while let op = take(allowAnd ? [.power, .times, .divide, .div, .mod, .and] : [.power, .times, .divide, .div, .mod]) {
            lhs = Self.binary(op, lhs, try unary())
        }
        return lhs
    }

    mutating func unary() throws(PcbQuery.Diagnostic) -> Node {
        let start = peek?.range.lowerBound ?? end
        guard let op = take([.not, .plus, .minus]) else { return try likeTerm() }
        let operand = try unary()
        return Node(range: start..<operand.range.upperBound, kind: .unary(op: op, operand: operand))
    }

    /// `Like` binds tighter than every Boolean operator; its operands are primaries.
    mutating func likeTerm() throws(PcbQuery.Diagnostic) -> Node {
        let lhs = try primary()
        guard let op = take([.like]) else { return lhs }
        let rhs = try primary()
        return Node(range: lhs.range.lowerBound..<rhs.range.upperBound, kind: .comparison(op: op, lhs: lhs, rhs: rhs))
    }

    mutating func primary() throws(PcbQuery.Diagnostic) -> Node {
        guard let token = peek else { throw error("Expected a value") }
        switch token.kind {
        case .number:
            guard let value = Double(token.text), value.isFinite else { throw error("Invalid number") }
            index += 1
            return Node(range: token.range, kind: .number(value: value))
        case .string:
            index += 1
            return Node(range: token.range, kind: .string(value: String(token.text.dropFirst().dropLast())))
        case .reserved where ["true", "false"].contains(token.text.lowercased()):
            index += 1
            return Node(range: token.range, kind: .boolean(value: token.text.lowercased() == "true"))
        case .identifier:
            index += 1
            guard take("(") != nil else { return Node(range: token.range, kind: .identifier(name: token.text)) }
            var arguments: [Node] = []
            if take(")") == nil {
                repeat { arguments.append(try lowLogic()) } while take(",") != nil
                guard take(")") != nil else { throw error("Expected , or ) in the arguments of \(token.text)") }
            }
            return Node(range: token.range.lowerBound..<tokens[index - 1].range.upperBound, kind: .call(name: token.text, arguments: arguments))
        case .symbol where token.text == "(":
            index += 1
            let inner = try lowLogic()
            guard let close = take(")") else { throw error("Expected )") }
            return Node(range: token.range.lowerBound..<close.range.upperBound, kind: .group(inner: inner))
        default:
            throw error("Expected a value")
        }
    }

    static func binary(_ op: Op, _ lhs: Node, _ rhs: Node) -> Node {
        Node(range: lhs.range.lowerBound..<rhs.range.upperBound, kind: .binary(op: op, lhs: lhs, rhs: rhs))
    }
}

extension PcbQuery.Diagnostic: Error {}

extension PcbQuery.Node: CustomStringConvertible {
    /// A prefix form for tests and the CLI: `(and IsPad (= Name 'U1'))`; groups print as their content.
    public var description: String {
        switch kind {
        case .number(let value): value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
        case .string(let value): "'\(value)'"
        case .boolean(let value): String(value)
        case .identifier(let name): name
        case .call(let name, let arguments): "\(name)(\(arguments.map(\.description).joined(separator: ", ")))"
        case .unary(let op, let operand): "(\(op.rawValue) \(operand))"
        case .binary(let op, let lhs, let rhs), .comparison(let op, let lhs, let rhs): "(\(op.rawValue) \(lhs) \(rhs))"
        case .between(let value, let low, let high): "(between \(value) \(low) \(high))"
        case .group(let inner): inner.description
        }
    }
}

// MARK: - Keyword catalogue

extension PcbQuery {
    /// One row catalogue (`PcbQueryCatalog.swift`, generated from the format reference tables).
    public struct Keyword: Sendable, Equatable, Codable {
        /// The spec's Editor group, which orders completions.
        public enum Group: String, Sendable, Codable, CaseIterable {
            case net = "Net", netClass = "Class", pair = "Pair", component = "Component", layer = "Layer"
            case objectType = "Object type", property = "Property", geometry = "Geometry", region = "Region", other = "Other"
        }
        /// Whether the model can supply the data a future evaluator needs, as the spec assesses it.
        public enum Evaluable: String, Sendable, Codable { case yes = "Yes", partial = "Partial", no = "No" }
        public struct Argument: Sendable, Equatable, Codable {
            public let name: String, type: String
            init(_ name: String, _ type: String) { self.name = name; self.type = type }
        }

        public let name: String
        public let aliases: [String]
        /// Altium's category (Attribute Checks, Fields, …, System Functions).
        public let category: String
        public let editorGroup: Group
        public let arguments: [Argument]
        /// Fixed interface values a property compares against (e.g. pad shapes), when the spec lists them.
        public let domain: [String]
        public let returns: String
        public let appliesTo: String
        public let meaning: String
        public let wildcards: Bool
        public let variadic: Bool
        public let evaluable: Evaluable
        /// The spec's required-data or missing-data explanation.
        public let evaluableNote: String
        public let docURL: String

        init(_ name: String, _ aliases: [String], _ category: String, _ editorGroup: Group, _ arguments: [Argument],
             _ domain: [String], _ returns: String, _ appliesTo: String, _ meaning: String, _ wildcards: Bool,
             _ variadic: Bool, _ evaluable: Evaluable, _ evaluableNote: String, _ docURL: String) {
            self.name = name; self.aliases = aliases; self.category = category; self.editorGroup = editorGroup
            self.arguments = arguments; self.domain = domain; self.returns = returns; self.appliesTo = appliesTo
            self.meaning = meaning; self.wildcards = wildcards; self.variadic = variadic; self.evaluable = evaluable
            self.evaluableNote = evaluableNote; self.docURL = docURL
        }
    }

    private static let keywordIndex = Dictionary(keywords.enumerated().map { ($1.name.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })

    /// The catalogue entry a name refers to, ignoring letter case. An alias resolves to its group's canonical (longest)
    /// name, e.g. `w` to Width, and `…MidLayer1`…`…MidLayer30` to the documented `…MidLayerN` family.
    public static func keyword(named name: String) -> Keyword? {
        let lower = name.lowercased(), digits = lower.reversed().prefix { $0.isASCII && $0.isNumber }.count
        var index = keywordIndex[lower]
        if index == nil, let n = Int(lower.suffix(digits)), (1...30).contains(n), lower.dropLast(digits).hasSuffix("midlayer") {
            index = keywordIndex[String(lower.dropLast(digits)) + "n"]
        }
        guard let index else { return nil }
        let row = keywords[index], canonical = ([row.name] + row.aliases).max { $0.count < $1.count }!
        return keywordIndex[canonical.lowercased()].map { keywords[$0] } ?? row
    }
}
