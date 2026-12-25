// A small language: lexer, recursive-descent parser, tree rewriting, printing
// and a tree-walking evaluator.
enum Token: Equatable { case number(Int), ident(String), string(String), op(String), keyword(String), lparen, rparen, lbrace, rbrace, comma, semicolon, eof }
struct SyntaxError: Error { var line: Int; var message: String }

struct Lexer {
    let source: [Character]; var position = 0; var line = 1
    static let keywords: Set<String> = ["let", "fn", "if", "else", "while", "return", "true", "false"]
    init(_ s: String) { source = Array(s) }
    mutating func next() throws -> Token {
        while position < source.count, source[position].isWhitespace { if source[position] == "\n" { line += 1 }; position += 1 }
        guard position < source.count else { return .eof }
        let c = source[position]
        if c.isNumber { var v = 0; while position < source.count, let d = source[position].wholeNumberValue { v = v &* 10 &+ d; position += 1 }; return .number(v) }
        if c.isLetter || c == "_" {
            let start = position
            while position < source.count, source[position].isLetter || source[position].isNumber || source[position] == "_" { position += 1 }
            let word = String(source[start..<position]); return Lexer.keywords.contains(word) ? .keyword(word) : .ident(word)
        }
        position += 1
        switch c {
        case "(": return .lparen
        case ")": return .rparen
        case "{": return .lbrace
        case "}": return .rbrace
        case ",": return .comma
        case ";": return .semicolon
        case "\"":
            let start = position
            while position < source.count, source[position] != "\"" { position += 1 }
            guard position < source.count else { throw SyntaxError(line: line, message: "unterminated string") }
            position += 1; return .string(String(source[start..<(position - 1)]))
        case "=", "<", ">", "!":
            if position < source.count, source[position] == "=" { position += 1; return .op(String(c) + "=") }
            return .op(String(c))
        case "+", "-", "*", "/", "%": return .op(String(c))
        case "&", "|": if position < source.count, source[position] == c { position += 1; return .op(String([c, c])) }; fallthrough
        default: throw SyntaxError(line: line, message: "unexpected \(c)")
        }
    }
}

indirect enum Expr {
    case number(Int), bool(Bool), string(String), variable(String)
    case unary(String, Expr), binary(String, Expr, Expr), call(String, [Expr]), conditional(Expr, Expr, Expr)
}
indirect enum Stmt {
    case let_(String, Expr), assign(String, Expr), expr(Expr), return_(Expr), block([Stmt])
    case if_(Expr, Stmt, Stmt?), while_(Expr, Stmt), function(String, [String], Stmt)
}

struct Parser {
    var lexer: Lexer; var token: Token = .eof
    init(_ s: String) throws { lexer = Lexer(s); token = try lexer.next() }
    mutating func advance() throws { token = try lexer.next() }
    mutating func expect(_ t: Token) throws { guard token == t else { throw SyntaxError(line: lexer.line, message: "expected \(t), found \(token)") }; try advance() }
    mutating func identifier() throws -> String { guard case .ident(let n) = token else { throw SyntaxError(line: lexer.line, message: "expected a name") }; try advance(); return n }
    static let precedence: [String: Int] = ["||": 1, "&&": 2, "==": 3, "!=": 3, "<": 4, ">": 4, "<=": 4, ">=": 4, "+": 5, "-": 5, "*": 6, "/": 6, "%": 6]
    mutating func program() throws -> [Stmt] { var out: [Stmt] = []; while token != .eof { out.append(try statement()) }; return out }
    mutating func block() throws -> Stmt { try expect(.lbrace); var out: [Stmt] = []; while token != .rbrace { out.append(try statement()) }; try advance(); return .block(out) }
    mutating func statement() throws -> Stmt {
        switch token {
        case .keyword("let"): try advance(); let n = try identifier(); try expect(.op("=")); let e = try expression(); try expect(.semicolon); return .let_(n, e)
        case .keyword("fn"):
            try advance(); let n = try identifier(); try expect(.lparen); var ps: [String] = []
            while token != .rparen { ps.append(try identifier()); if token == .comma { try advance() } }
            try advance(); return .function(n, ps, try block())
        case .keyword("if"):
            try advance(); let c = try expression(); let t = try block(); var e: Stmt?
            if token == .keyword("else") { try advance(); e = token == .keyword("if") ? try statement() : try block() }
            return .if_(c, t, e)
        case .keyword("while"): try advance(); let c = try expression(); return .while_(c, try block())
        case .keyword("return"): try advance(); let e = try expression(); try expect(.semicolon); return .return_(e)
        case .lbrace: return try block()
        default:
            let e = try expression()
            if case .variable(let n) = e, token == .op("=") { try advance(); let v = try expression(); try expect(.semicolon); return .assign(n, v) }
            try expect(.semicolon); return .expr(e)
        }
    }
    mutating func expression(_ minimum: Int = 1) throws -> Expr {
        var lhs = try unary()
        while case .op(let o) = token, let p = Parser.precedence[o], p >= minimum { try advance(); lhs = .binary(o, lhs, try expression(p + 1)) }
        return lhs
    }
    mutating func unary() throws -> Expr {
        if case .op(let o) = token, o == "-" || o == "!" { try advance(); return .unary(o, try unary()) }
        return try primary()
    }
    mutating func primary() throws -> Expr {
        let t = token; try advance()
        switch t {
        case .number(let n): return .number(n)
        case .string(let s): return .string(s)
        case .keyword("true"): return .bool(true)
        case .keyword("false"): return .bool(false)
        case .keyword("if"): let c = try expression(); try expect(.lbrace); let a = try expression(); try expect(.rbrace); try expect(.keyword("else")); try expect(.lbrace); let b = try expression(); try expect(.rbrace); return .conditional(c, a, b)
        case .lparen: let e = try expression(); try expect(.rparen); return e
        case .ident(let n):
            guard token == .lparen else { return .variable(n) }
            try advance(); var args: [Expr] = []
            while token != .rparen { args.append(try expression()); if token == .comma { try advance() } }
            try advance(); return .call(n, args)
        default: throw SyntaxError(line: lexer.line, message: "unexpected \(t)")
        }
    }
}

// Rewriting: constant folding and simplification.
func fold(_ e: Expr) -> Expr {
    switch e {
    case .unary(let o, let x):
        let x = fold(x)
        if case .number(let n) = x, o == "-" { return .number(0 &- n) }
        if case .bool(let b) = x, o == "!" { return .bool(!b) }
        return .unary(o, x)
    case .binary(let o, let l, let r):
        let l = fold(l), r = fold(r)
        if case .number(let a) = l, case .number(let b) = r {
            switch o { case "+": return .number(a &+ b); case "-": return .number(a &- b); case "*": return .number(a &* b); case "<": return .bool(a < b); case "==": return .bool(a == b); default: break }
        }
        if case .number(0) = r, o == "+" || o == "-" { return l }
        if case .number(1) = r, o == "*" { return l }
        return .binary(o, l, r)
    case .call(let n, let args): return .call(n, args.map(fold))
    case .conditional(let c, let a, let b):
        let c = fold(c)
        if case .bool(let v) = c { return v ? fold(a) : fold(b) }
        return .conditional(c, fold(a), fold(b))
    default: return e
    }
}
func fold(_ s: Stmt) -> Stmt {
    switch s {
    case .let_(let n, let e): return .let_(n, fold(e))
    case .assign(let n, let e): return .assign(n, fold(e))
    case .expr(let e): return .expr(fold(e))
    case .return_(let e): return .return_(fold(e))
    case .block(let b): return .block(b.map(fold))
    case .if_(let c, let t, let e): return .if_(fold(c), fold(t), e.map(fold))
    case .while_(let c, let b): return .while_(fold(c), fold(b))
    case .function(let n, let p, let b): return .function(n, p, fold(b))
    }
}

struct Printer {
    var out = ""; var depth = 0
    mutating func line(_ s: String) { out += String(repeating: "  ", count: depth) + s + "\n" }
    func text(_ e: Expr) -> String {
        switch e {
        case .number(let n): return String(n)
        case .bool(let b): return b ? "true" : "false"
        case .string(let s): return "\"\(s)\""
        case .variable(let n): return n
        case .unary(let o, let x): return o + text(x)
        case .binary(let o, let l, let r): return "(\(text(l)) \(o) \(text(r)))"
        case .call(let n, let a): return n + "(" + a.map(text).joined(separator: ", ") + ")"
        case .conditional(let c, let a, let b): return "if \(text(c)) { \(text(a)) } else { \(text(b)) }"
        }
    }
    mutating func print(_ s: Stmt) {
        switch s {
        case .let_(let n, let e): line("let \(n) = \(text(e));")
        case .assign(let n, let e): line("\(n) = \(text(e));")
        case .expr(let e): line(text(e) + ";")
        case .return_(let e): line("return \(text(e));")
        case .block(let b): line("{"); depth += 1; for x in b { print(x) }; depth -= 1; line("}")
        case .if_(let c, let t, let e): line("if \(text(c))"); print(t); if let e { line("else"); print(e) }
        case .while_(let c, let b): line("while \(text(c))"); print(b)
        case .function(let n, let p, let b): line("fn \(n)(\(p.joined(separator: ", ")))"); print(b)
        }
    }
}

enum Value: Equatable { case int(Int), bool(Bool), string(String), unit }
struct RuntimeError: Error { var message: String }
final class Scope { var values: [String: Value] = [:]; let parent: Scope?; init(_ p: Scope?) { parent = p }
    func lookup(_ n: String) -> Value? { values[n] ?? parent?.lookup(n) }
    func assign(_ n: String, _ v: Value) -> Bool { if values[n] != nil { values[n] = v; return true }; return parent?.assign(n, v) ?? false } }
final class Interpreter {
    var functions: [String: ([String], Stmt)] = [:]; var steps = 0; var output: [String] = []
    func eval(_ e: Expr, _ s: Scope) throws -> Value {
        steps += 1
        switch e {
        case .number(let n): return .int(n)
        case .bool(let b): return .bool(b)
        case .string(let x): return .string(x)
        case .variable(let n): guard let v = s.lookup(n) else { throw RuntimeError(message: "undefined \(n)") }; return v
        case .unary(let o, let x):
            switch (o, try eval(x, s)) { case ("-", .int(let n)): return .int(0 &- n); case ("!", .bool(let b)): return .bool(!b); default: throw RuntimeError(message: "bad operand of \(o)") }
        case .binary("&&", let l, let r): guard case .bool(let a) = try eval(l, s) else { throw RuntimeError(message: "&&") }; return a ? try eval(r, s) : .bool(false)
        case .binary("||", let l, let r): guard case .bool(let a) = try eval(l, s) else { throw RuntimeError(message: "||") }; return a ? .bool(true) : try eval(r, s)
        case .binary(let o, let l, let r):
            switch (try eval(l, s), try eval(r, s)) {
            case (.int(let a), .int(let b)):
                switch o {
                case "+": return .int(a &+ b)
                case "-": return .int(a &- b)
                case "*": return .int(a &* b)
                case "/": guard b != 0 else { throw RuntimeError(message: "division by zero") }; return .int(a / b)
                case "%": guard b != 0 else { throw RuntimeError(message: "division by zero") }; return .int(a % b)
                case "<": return .bool(a < b)
                case ">": return .bool(a > b)
                case "<=": return .bool(a <= b)
                case ">=": return .bool(a >= b)
                case "==": return .bool(a == b)
                case "!=": return .bool(a != b)
                default: throw RuntimeError(message: "unknown operator \(o)")
                }
            case (.string(let a), .string(let b)) where o == "+": return .string(a + b)
            case (let a, let b) where o == "==": return .bool(a == b)
            default: throw RuntimeError(message: "bad operands of \(o)")
            }
        case .conditional(let c, let a, let b): guard case .bool(let v) = try eval(c, s) else { throw RuntimeError(message: "condition") }; return try eval(v ? a : b, s)
        case .call("print", let args): output.append(try args.map { "\(try eval($0, s))" }.joined(separator: " ")); return .unit
        case .call("str", let args): if case .int(let n) = try eval(args[0], s) { return .string(String(n)) }; return .string("?")
        case .call("len", let args): if case .string(let x) = try eval(args[0], s) { return .int(x.count) }; return .int(0)
        case .call(let n, let args):
            guard let (params, body) = functions[n] else { throw RuntimeError(message: "undefined function \(n)") }
            let scope = Scope(nil)
            for (p, a) in zip(params, args) { scope.values[p] = try eval(a, s) }
            return try run(body, scope) ?? .unit
        }
    }
    func run(_ st: Stmt, _ s: Scope) throws -> Value? {
        switch st {
        case .let_(let n, let e): s.values[n] = try eval(e, s)
        case .assign(let n, let e): let v = try eval(e, s); guard s.assign(n, v) else { throw RuntimeError(message: "undefined \(n)") }
        case .expr(let e): _ = try eval(e, s)
        case .return_(let e): return try eval(e, s)
        case .block(let b): let inner = Scope(s); for x in b { if let v = try run(x, inner) { return v } }
        case .if_(let c, let t, let e): guard case .bool(let v) = try eval(c, s) else { throw RuntimeError(message: "condition") }; if v { return try run(t, s) } else if let e { return try run(e, s) }
        case .while_(let c, let b): while case .bool(true) = try eval(c, s) { if let v = try run(b, s) { return v } }
        case .function(let n, let p, let b): functions[n] = (p, b)
        }
        return nil
    }
}

let program = """
fn fib(n) { if n < 2 { return n; } return fib(n - 1) + fib(n - 2); }
fn gcd(a, b) { while b != 0 { let t = a % b; a = b; b = t; } return a; }
fn collatz(n) { let steps = 0; while n != 1 { if n % 2 == 0 { n = n / 2; } else { n = 3 * n + 1; } steps = steps + 1; } return steps; }
fn repeat(s, n) { let out = ""; while n > 0 { out = out + s; n = n - 1; } return out; }
fn classify(n) { return if n % 15 == 0 { "fizzbuzz" } else { if n % 5 == 0 { "buzz" } else { if n % 3 == 0 { "fizz" } else { str(n) } } }; }
fn isPrime(n) { if n < 2 { return false; } let d = 2; while d * d <= n { if n % d == 0 { return false; } d = d + 1; } return true; }
let i = 0; let total = 0 + 0 * 1;
while i < 40 {
  total = total + collatz(i + 1) + gcd(i * 12 + 1 * 0, 18 + 0) + len(repeat("ab", i % 5)) + (2 * 3 + 4);
  if isPrime(i) && !(i == 2) || i == 39 { print(classify(i), total, true == !false); } else if i % 10 == 0 { print("ten", -i); }
  i = i + 1;
}
print(fib(15), if 1 < 2 { "yes" } else { "no" });
"""
var total = 0
for round in 0..<6 {
    do {
        var parser = try Parser(program + "let round\(round) = \(round) + 0;")
        let tree = try parser.program()
        let folded = tree.map(fold)
        var printer = Printer(); for s in folded { printer.print(s) }
        var reparsed = try Parser(printer.out); let again = try reparsed.program()
        var second = Printer(); for s in again.map(fold) { second.print(s) }
        total &+= printer.out.count + (second.out == printer.out ? 1 : 0)
        let interpreter = Interpreter(); let globals = Scope(nil)
        for s in folded { _ = try interpreter.run(s, globals) }
        total &+= interpreter.steps + interpreter.output.reduce(0) { $0 + $1.count }
        var broken = try Parser("let x = (1 + ; fn"); _ = try broken.program()
    } catch let e as SyntaxError { total &+= e.line + e.message.count } catch let e as RuntimeError { total &+= e.message.count } catch {}
}
print(total)
