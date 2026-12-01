// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
/// A recursive-descent parser with a Pratt expression parser, per the spec's
/// Swift-native front-end plan. Parsing and (later) semantic analysis stay
/// separate.
public struct Parser {
    private let tokens: [Token]
    private var position = 0
    /// Extra statements produced by the statement just parsed (multi-declarator
    /// `let a = 1, b = 2` yields the tail here); statement-list loops drain them.
    private var pendingStatements: [Statement] = []
    /// True while parsing a generator body, so `yield` is a contextual keyword
    /// there and a plain identifier everywhere else. Reset inside nested functions.
    private var inGenerator = false

    public init(_ tokens: [Token]) {
        self.tokens = tokens
    }

    /// Consumes and returns the statements queued by the last `parseStatement`.
    private mutating func takePending() -> [Statement] {
        defer { pendingStatements.removeAll(keepingCapacity: true) }
        return pendingStatements
    }

    public static func parse(_ source: String) throws -> Program {
        var lexer = Lexer(source)
        var parser = Parser(try lexer.tokenize())
        return try parser.parseProgram()
    }

    /// Parses a single expression (for expression-compilation mode), requiring
    /// that it consumes the whole input.
    public static func parseExpressionSource(_ source: String) throws -> Expression {
        var lexer = Lexer(source)
        var parser = Parser(try lexer.tokenize())
        let expression = try parser.parseExpression()
        guard parser.isAtEnd else {
            throw CompilerError.parse("unexpected trailing tokens", line: parser.current.line, column: parser.current.column)
        }
        return expression
    }

    /// Parses a statement list (for a Code-node body).
    public static func parseStatements(_ source: String) throws -> [Statement] {
        var lexer = Lexer(source)
        var parser = Parser(try lexer.tokenize())
        var statements: [Statement] = []
        while !parser.isAtEnd {
            statements.append(try parser.parseStatement())
            statements.append(contentsOf: parser.takePending())
        }
        return statements
    }

    public mutating func parseProgram() throws -> Program {
        var declarations: [Declaration] = []
        while !isAtEnd {
            declarations.append(try parseDeclaration())
        }
        return Program(declarations: declarations)
    }

    // MARK: - Declarations

    private mutating func parseDeclaration() throws -> Declaration {
        let doc = current.doc
        var isExported = false
        if matchKeyword(.export) { isExported = true }

        if isIdentifier("interface") {
            advance()
            return .interfaceDecl(try parseInterface(isExported: isExported, doc: doc))
        }
        if isIdentifier("type"), peekPunct(2, "=") {
            advance()
            return .typeAlias(try parseTypeAlias(isExported: isExported, doc: doc))
        }

        var isAsync = false
        if isIdentifier("async") {
            isAsync = true
            advance()
        }

        try expectKeyword(.function, "expected declaration")
        return .function(try parseFunction(isExported: isExported, isAsync: isAsync, doc: doc))
    }

    private mutating func parseInterface(isExported: Bool, doc: String?) throws -> InterfaceDecl {
        let name = try expectIdentifier("expected interface name")
        try expectPunct("{", "expected `{`")
        var members: [InterfaceMember] = []
        while !checkPunct("}") && !isAtEnd {
            let memberDoc = current.doc
            if isIdentifier("readonly") { advance() }
            let memberName = try expectIdentifier("expected member name")
            if matchPunct("(") {
                var parameters: [Parameter] = []
                while !checkPunct(")") {
                    parameters.append(try parseParameter())
                    if !matchPunct(",") { break }
                }
                try expectPunct(")", "expected `)`")
                var returnType: TypeRef?
                if matchPunct(":") { returnType = try parseType() }
                members.append(.method(name: memberName, parameters: parameters,
                                       returnType: returnType, doc: memberDoc))
            } else {
                var optional = false
                if matchPunct("?") { optional = true }
                var type: TypeRef?
                if matchPunct(":") { type = try parseType() }
                members.append(.property(name: memberName, type: type,
                                         optional: optional, doc: memberDoc))
            }
            _ = matchPunct(";")
            _ = matchPunct(",")
        }
        try expectPunct("}", "expected `}`")
        return InterfaceDecl(isExported: isExported, name: name, members: members, doc: doc)
    }

    private mutating func parseTypeAlias(isExported: Bool, doc: String?) throws -> TypeAliasDecl {
        let name = try expectIdentifier("expected type name")
        try expectPunct("=", "expected `=`")
        var union: [UnionMember] = []
        _ = matchPunct("|") // optional leading `|`
        union.append(try parseUnionMember())
        while matchPunct("|") { union.append(try parseUnionMember()) }
        _ = matchPunct(";")
        return TypeAliasDecl(isExported: isExported, name: name, union: union, doc: doc)
    }

    private mutating func parseUnionMember() throws -> UnionMember {
        if case let .string(value) = current.kind {
            advance()
            return .stringLiteral(value)
        }
        return .type(try parseType())
    }

    private func isIdentifier(_ word: String) -> Bool {
        if case let .identifier(name) = current.kind { return name == word }
        return false
    }

    private mutating func parseFunction(isExported: Bool, isAsync: Bool, doc: String?) throws -> FunctionDecl {
        let isGenerator = matchPunct("*") // `function* name() {}`
        let name = try expectIdentifier("expected function name")
        try expectPunct("(", "expected `(`")
        var parameters: [Parameter] = []
        while !checkPunct(")") {
            parameters.append(try parseParameter())
            if !matchPunct(",") { break }
        }
        try expectPunct(")", "expected `)`")

        var returnType: TypeRef?
        if matchPunct(":") { returnType = try parseType() }

        try expectPunct("{", "expected `{`")
        // `yield` is a keyword only inside this generator's own body.
        let savedInGenerator = inGenerator
        inGenerator = isGenerator
        let body = try parseBlockBody()
        inGenerator = savedInGenerator
        return FunctionDecl(isExported: isExported, isAsync: isAsync, name: name,
                            parameters: parameters, returnType: returnType, body: body, doc: doc,
                            isGenerator: isGenerator)
    }

    private mutating func parseParameter() throws -> Parameter {
        let isRest = matchPunct("...")
        // Destructuring parameter on a function declaration: `function f({ a, b })`,
        // `function g([x], { y } = {})`. (Arrows already take these via
        // parseFunctionParameter; this brings declarations to parity.)
        if checkPunct("{") || checkPunct("[") {
            let pattern = try parseBindingPattern()
            var defaultValue: Expression?
            if matchPunct("=") { defaultValue = try parseExpression() }
            return Parameter(name: "", defaultValue: defaultValue, isRest: isRest, pattern: pattern)
        }
        let name = try expectIdentifier("expected parameter name")
        var optional = false
        if matchPunct("?") { optional = true }
        var type: TypeRef?
        if matchPunct(":") { type = try parseType() }
        var defaultValue: Expression?
        if matchPunct("=") { defaultValue = try parseExpression() }
        return Parameter(name: name, type: type, optional: optional, defaultValue: defaultValue, isRest: isRest)
    }

    private mutating func parseType() throws -> TypeRef {
        let name = try expectIdentifier("expected type name")
        var type: TypeRef
        if matchPunct("<") {
            var arguments: [TypeRef] = []
            if !checkPunct(">") {
                arguments.append(try parseType())
                while matchPunct(",") { arguments.append(try parseType()) }
            }
            try expectPunct(">", "expected `>`")
            type = .generic(name, arguments)
        } else {
            type = .named(name)
        }
        while checkPunct("[") && peekPunct(1, "]") {
            advance(); advance()
            type = .array(type)
        }
        return type
    }

    // MARK: - Statements

    private mutating func parseBlockBody() throws -> [Statement] {
        var statements: [Statement] = []
        while !checkPunct("}") && !isAtEnd {
            statements.append(try parseStatement())
            statements.append(contentsOf: takePending())
        }
        try expectPunct("}", "expected `}`")
        return statements
    }

    private mutating func parseBlockOrStatement() throws -> [Statement] {
        if matchPunct("{") { return try parseBlockBody() }
        let statement = try parseStatement()
        return [statement] + takePending()
    }

    private mutating func parseStatement() throws -> Statement {
        if matchPunct(";") { return .block([]) } // empty statement (e.g. `if (x) ; else …`)
        // Labeled statement `name: <statement>` — the target of `break name` /
        // `continue name`. A plain identifier followed by `:` at statement position
        // is unambiguous: a ternary would have a `?` first, a block starts with `{`,
        // and `case`/`default` labels are handled inside the switch parser.
        if case let .identifier(name) = current.kind, peekPunct(1, ":") {
            advance() // label name
            advance() // ':'
            return .labeled(label: name, body: try parseStatement())
        }
        if matchKeyword(.throw) {
            let value = try parseCommaSequence()
            _ = matchPunct(";")
            return .throwStmt(value)
        }
        if matchKeyword(.return) {
            if matchPunct(";") { return .returnStmt(nil) }
            if checkPunct("}") { return .returnStmt(nil) } // `return` as the last statement in a block
            let value = try parseCommaSequence() // `return a, b` is a sequence
            _ = matchPunct(";")
            return .returnStmt(value)
        }
        if let kind = matchVarKind() {
            let first = try parseDeclarator(kind)
            // Multi-declarator `let a = 1, b = 2, …`: extra declarators are queued and
            // drained by the enclosing statement-list loop (same scope, in order).
            while matchPunct(",") { pendingStatements.append(try parseDeclarator(kind)) }
            _ = matchPunct(";")
            return first
        }
        if matchKeyword(.if) {
            try expectPunct("(", "expected `(` after `if`")
            let condition = try parseCommaSequence()
            try expectPunct(")", "expected `)`")
            let thenBody = try parseBlockOrStatement()
            var elseBody: [Statement]?
            if matchKeyword(.else) { elseBody = try parseBlockOrStatement() }
            return .ifStmt(condition: condition, then: thenBody, elseBody: elseBody)
        }
        if matchKeyword(.while) {
            try expectPunct("(", "expected `(` after `while`")
            let condition = try parseCommaSequence()
            try expectPunct(")", "expected `)`")
            return .whileStmt(condition: condition, body: try parseBlockOrStatement())
        }
        if matchKeyword(.do) {
            let body = try parseBlockOrStatement()
            try expectKeyword(.while, "expected `while` after `do` body")
            try expectPunct("(", "expected `(` after `while`")
            let condition = try parseCommaSequence()
            try expectPunct(")", "expected `)`")
            _ = matchPunct(";")
            return .doWhile(body: body, condition: condition)
        }
        if matchKeyword(.for) { return try parseForStatement() }
        if matchKeyword(.switch) { return try parseSwitchStatement() }
        if case .keyword(.break) = current.kind {
            let keywordLine = current.line
            advance()
            let label = parseOptionalJumpLabel(afterLine: keywordLine)
            _ = matchPunct(";")
            return .breakStmt(label: label)
        }
        if case .keyword(.continue) = current.kind {
            let keywordLine = current.line
            advance()
            let label = parseOptionalJumpLabel(afterLine: keywordLine)
            _ = matchPunct(";")
            return .continueStmt(label: label)
        }
        if matchKeyword(.try) { return try parseTryStatement() }
        if matchKeyword(.class) { return .classDecl(try parseClass()) }
        if matchKeyword(.export) { return try parseExport() }
        // Static `import` (not dynamic `import(...)` or `import.meta`).
        if isIdentifier("import"), !peekPunct(1, "("), !peekPunct(1, ".") { return try parseImport() }
        if checkPunct("{") {
            advance()
            return .block(try parseBlockBody())
        }
        // A *named* function at statement position is a hoisted declaration;
        // anonymous function expressions still flow through parsePrimary. `function*`
        // (a generator declaration) starts with `*` before the name.
        if case .keyword(.function) = current.kind, peekIsName(1) || peekPunct(1, "*") {
            advance()
            return .functionDecl(try parseFunction(isExported: false, isAsync: false, doc: nil))
        }
        if isIdentifier("async"), case .keyword(.function) = peekKind(1) {
            advance(); advance()
            return .functionDecl(try parseFunction(isExported: false, isAsync: true, doc: nil))
        }
        let expression = try parseCommaSequence()
        _ = matchPunct(";")
        return .expression(expression)
    }

    private mutating func matchVarKind() -> VarKind? {
        if matchKeyword(.const) { return .const }
        if matchKeyword(.let) { return .letKind }
        if matchKeyword(.var) { return .varKind }
        return nil
    }

    /// One declarator after the `const`/`let`/`var` kind — a destructuring pattern
    /// (`{…}`/`[…]`) or a simple binding. Does not consume the trailing `,`/`;`.
    private mutating func parseDeclarator(_ kind: VarKind) throws -> Statement {
        if checkPunct("{") || checkPunct("[") {
            let pattern = try parseBindingPattern()
            var value: Expression?
            if matchPunct("=") { value = try parseExpression() }
            return .destructuring(kind: kind, pattern: pattern, value: value)
        }
        return try finishVariable(kind)
    }

    /// A variable binding after its `const`/`let`/`var` kind is consumed. Does not
    /// eat the trailing `;` — callers (statement, for-header) decide.
    private mutating func finishVariable(_ kind: VarKind) throws -> Statement {
        let name = try expectIdentifier("expected variable name")
        var type: TypeRef?
        if matchPunct(":") { type = try parseType() }
        var value: Expression?
        if matchPunct("=") { value = try parseExpression() }
        return .variable(kind: kind, name: name, type: type, value: value)
    }

    /// `for` after the keyword: distinguishes `for (x of|in …)` from a C-style
    /// `for (init; cond; update)` by looking past the loop variable.
    private mutating func parseForStatement() throws -> Statement {
        try expectPunct("(", "expected `(` after `for`")
        let declareKind = matchVarKind()

        // for-of / for-in with a simple identifier target: `for (const x of xs)`.
        if case let .identifier(name) = current.kind,
           peekIsIdentifier(1, "of") || peekIsIdentifier(1, "in") {
            advance() // loop variable
            return try finishForInOf(declareKind, .identifier(name: name, defaultValue: nil))
        }
        // for-of / for-in with a destructuring target: `for (const [k, v] of map)`.
        // A declaration kind disambiguates this from a C-style expression init.
        if declareKind != nil, checkPunct("{") || checkPunct("[") {
            let pattern = try parseBindingPattern()
            if isIdentifier("of") || isIdentifier("in") {
                return try finishForInOf(declareKind, pattern)
            }
            // Not `of`/`in`: a C-style leading destructuring declarator.
            var value: Expression?
            if matchPunct("=") { value = try parseExpression() }
            var initializer: [Statement] = [.destructuring(kind: declareKind!, pattern: pattern, value: value)]
            while matchPunct(",") { initializer.append(try parseDeclarator(declareKind!)) }
            return try finishForC(initializer)
        }

        var initializer: [Statement] = []
        if let declareKind {
            initializer.append(try parseDeclarator(declareKind))
            while matchPunct(",") { initializer.append(try parseDeclarator(declareKind)) }
        } else if !checkPunct(";") {
            initializer.append(.expression(try parseCommaSequence()))
        }
        return try finishForC(initializer)
    }

    /// After the loop target and the `of`/`in` keyword position: consumes the
    /// keyword, the source expression, `)`, and the body.
    private mutating func finishForInOf(_ declareKind: VarKind?, _ target: BindingPattern) throws -> Statement {
        let isOf = isIdentifier("of")
        advance() // `of` / `in`
        let source = try parseCommaSequence()
        try expectPunct(")", "expected `)`")
        let body = try parseBlockOrStatement()
        return isOf
            ? .forOf(declareKind: declareKind, target: target, iterable: source, body: body)
            : .forIn(declareKind: declareKind, target: target, object: source, body: body)
    }

    /// The `; condition ; update )` tail of a C-style `for`, given its initializer.
    private mutating func finishForC(_ initializer: [Statement]) throws -> Statement {
        try expectPunct(";", "expected `;` in `for` header")
        var condition: Expression?
        if !checkPunct(";") { condition = try parseCommaSequence() }
        try expectPunct(";", "expected `;` in `for` header")
        var update: Expression?
        if !checkPunct(")") { update = try parseCommaSequence() }
        try expectPunct(")", "expected `)`")
        return .forC(initializer: initializer, condition: condition, update: update,
                     body: try parseBlockOrStatement())
    }

    private mutating func parseSwitchStatement() throws -> Statement {
        try expectPunct("(", "expected `(` after `switch`")
        // The subject is a full expression, including a comma sequence — minifiers
        // emit `switch (a = {}, f) { … }` to fold a side effect into the head.
        let subject = try parseCommaSequence()
        try expectPunct(")", "expected `)`")
        try expectPunct("{", "expected `{`")
        var cases: [SwitchCase] = []
        var defaultBody: [Statement]?
        while !checkPunct("}") && !isAtEnd {
            if matchKeyword(.case) {
                let test = try parseExpression()
                try expectPunct(":", "expected `:` after case label")
                cases.append(SwitchCase(test: test, body: try parseSwitchClauseBody()))
            } else if matchKeyword(.default) {
                try expectPunct(":", "expected `:` after `default`")
                defaultBody = try parseSwitchClauseBody()
            } else {
                throw CompilerError.parse("expected `case` or `default`", line: current.line, column: current.column)
            }
        }
        try expectPunct("}", "expected `}`")
        return .switchStmt(subject: subject, cases: cases, defaultBody: defaultBody)
    }

    /// Statements of one `case`/`default` clause, up to the next label or `}`.
    private mutating func parseSwitchClauseBody() throws -> [Statement] {
        var statements: [Statement] = []
        while !checkPunct("}") && !isAtEnd && !checkKeyword(.case) && !checkKeyword(.default) {
            statements.append(try parseStatement())
            statements.append(contentsOf: takePending())
        }
        return statements
    }

    private mutating func parseTryStatement() throws -> Statement {
        try expectPunct("{", "expected `{` after `try`")
        let body = try parseBlockBody()
        var catchName: String?
        var catchBody: [Statement]?
        var finallyBody: [Statement]?
        if matchKeyword(.catch) {
            if matchPunct("(") {
                catchName = try expectIdentifier("expected catch binding name")
                try expectPunct(")", "expected `)`")
            }
            try expectPunct("{", "expected `{` after `catch`")
            catchBody = try parseBlockBody()
        }
        if matchKeyword(.finally) {
            try expectPunct("{", "expected `{` after `finally`")
            finallyBody = try parseBlockBody()
        }
        guard catchBody != nil || finallyBody != nil else {
            throw CompilerError.parse("`try` needs a `catch` or `finally`", line: current.line, column: current.column)
        }
        return .tryStmt(body: body, catchName: catchName, catchBody: catchBody, finallyBody: finallyBody)
    }

    private mutating func parseClass() throws -> ClassDecl {
        let name = try expectIdentifier("expected class name")
        var superName: String?
        if isIdentifier("extends") {
            advance()
            var chain = try expectIdentifier("expected superclass name")
            while matchPunct(".") { chain += "." + (try expectPropertyName("expected superclass name")) }
            superName = chain
        }
        try expectPunct("{", "expected `{`")
        var members: [ClassMember] = []
        while !checkPunct("}") && !isAtEnd {
            if matchPunct(";") { continue }
            var isStatic = false
            if isIdentifier("static"), !peekPunct(1, "(") { isStatic = true; advance() }
            var isAsync = false
            if isIdentifier("async"), peekIsName(1) || peekPunct(1, "[") { isAsync = true; advance() }
            var kind: PropertyKind = .normal
            if isIdentifier("get"), peekIsName(1) || peekPunct(1, "[") { advance(); kind = .getter }
            else if isIdentifier("set"), peekIsName(1) || peekPunct(1, "[") { advance(); kind = .setter }
            // A computed member name `[expr]` (`[Symbol.iterator]() {}`, `[k]() {}`).
            var computedKey: Expression?
            var memberName = ""
            if matchPunct("[") {
                computedKey = try parseExpression()
                try expectPunct("]", "expected `]` after computed member name")
            } else {
                memberName = try expectPropertyName("expected class member name")
            }
            if matchPunct("(") {
                var parameters: [Parameter] = []
                while !checkPunct(")") {
                    parameters.append(try parseFunctionParameter())
                    if !matchPunct(",") { break }
                }
                try expectPunct(")", "expected `)`")
                if matchPunct(":") { _ = try parseType() } // return-type annotation, ignored
                try expectPunct("{", "expected `{`")
                members.append(.method(name: memberName, isStatic: isStatic, isAsync: isAsync, kind: kind,
                                       parameters: parameters, body: try parseBlockBody(), computedKey: computedKey))
            } else {
                if matchPunct(":") { _ = try parseType() } // field-type annotation, ignored
                var value: Expression?
                if matchPunct("=") { value = try parseExpression() }
                _ = matchPunct(";")
                members.append(.field(name: memberName, isStatic: isStatic, value: value, computedKey: computedKey))
            }
        }
        try expectPunct("}", "expected `}`")
        return ClassDecl(name: name, superName: superName, members: members)
    }

    /// A destructuring target: `{ a, b: t, ...rest }`, `[a, , b, ...rest]`, or a name.
    private mutating func parseBindingPattern() throws -> BindingPattern {
        if matchPunct("{") {
            var properties: [ObjectPatternEntry] = []
            var rest: String?
            while !checkPunct("}") {
                if matchPunct("...") { rest = try expectIdentifier("expected rest binding name"); break }
                let key = try expectPropertyName("expected property name")
                var target: BindingPattern
                if matchPunct(":") { target = try parseBindingPattern() }
                else { target = .identifier(name: key, defaultValue: nil) }
                if matchPunct("="), case let .identifier(name, _) = target {
                    target = .identifier(name: name, defaultValue: try parseExpression())
                }
                properties.append(ObjectPatternEntry(key: key, target: target))
                if !matchPunct(",") { break }
            }
            try expectPunct("}", "expected `}`")
            return .object(properties: properties, rest: rest)
        }
        if matchPunct("[") {
            var elements: [BindingPattern?] = []
            var rest: BindingPattern?
            while !checkPunct("]") {
                if checkPunct(",") { advance(); elements.append(nil); continue } // hole
                if matchPunct("...") { rest = try parseBindingPattern(); break }
                var target = try parseBindingPattern()
                if matchPunct("="), case let .identifier(name, _) = target {
                    target = .identifier(name: name, defaultValue: try parseExpression())
                }
                elements.append(target)
                if !matchPunct(",") { break }
            }
            try expectPunct("]", "expected `]`")
            return .array(elements: elements, rest: rest)
        }
        return .identifier(name: try expectIdentifier("expected binding name"), defaultValue: nil)
    }

    /// `(params) { body }` after a method/accessor name — parsed as an arrow node
    /// (the interpreter rebinds `this` for methods; params support default/rest/pattern).
    private mutating func parseMethodTail(isAsync: Bool = false) throws -> Expression {
        let saved = inGenerator; inGenerator = false; defer { inGenerator = saved } // a nested method is not this generator
        try expectPunct("(", "expected `(`")
        var parameters: [Parameter] = []
        while !checkPunct(")") {
            parameters.append(try parseFunctionParameter())
            if !matchPunct(",") { break }
        }
        try expectPunct(")", "expected `)`")
        if matchPunct(":") { _ = try parseType() }
        try expectPunct("{", "expected `{`")
        return .arrow(parameters: parameters, body: .block(try parseBlockBody()), isAsync: isAsync, isArrow: false)
    }

    private mutating func parseImport() throws -> Statement {
        advance() // import
        // Side-effect import: `import 'path';`
        if case let .string(path) = current.kind {
            advance(); _ = matchPunct(";")
            return .importDecl(path: path, defaultName: nil, namespace: nil, named: [])
        }
        var defaultName: String?
        var namespace: String?
        var named: [ImportSpecifier] = []
        if case .identifier = current.kind {
            defaultName = try expectIdentifier("expected import name")
            _ = matchPunct(",")
        }
        if matchPunct("*") {
            if isIdentifier("as") { advance() }
            namespace = try expectIdentifier("expected namespace name after `* as`")
        } else if matchPunct("{") {
            while !checkPunct("}") {
                let imported = try expectPropertyName("expected import specifier")
                var local = imported
                if isIdentifier("as") { advance(); local = try expectIdentifier("expected local name after `as`") }
                named.append(ImportSpecifier(imported: imported, local: local))
                if !matchPunct(",") { break }
            }
            try expectPunct("}", "expected `}`")
        }
        if isIdentifier("from") { advance() }
        guard case let .string(path) = current.kind else {
            throw CompilerError.parse("expected module path", line: current.line, column: current.column)
        }
        advance(); _ = matchPunct(";")
        return .importDecl(path: path, defaultName: defaultName, namespace: namespace, named: named)
    }

    private mutating func parseExport() throws -> Statement {
        if matchKeyword(.default) {
            let value = try parseExpression()
            _ = matchPunct(";")
            return .exportDecl(declaration: nil, named: [], defaultValue: value)
        }
        if matchPunct("{") {
            var named: [ExportSpecifier] = []
            while !checkPunct("}") {
                let local = try expectPropertyName("expected export specifier")
                var exported = local
                if isIdentifier("as") { advance(); exported = try expectPropertyName("expected exported name after `as`") }
                named.append(ExportSpecifier(local: local, exported: exported))
                if !matchPunct(",") { break }
            }
            try expectPunct("}", "expected `}`")
            if isIdentifier("from") { advance(); if case .string = current.kind { advance() } } // re-export path ignored
            _ = matchPunct(";")
            return .exportDecl(declaration: nil, named: named, defaultValue: nil)
        }
        // `export <declaration>` — const/let/var/function/class.
        return .exportDecl(declaration: try parseStatement(), named: [], defaultValue: nil)
    }

    private mutating func parseCommaSequence() throws -> Expression {
        var expressions = [try parseExpression()]
        while matchPunct(",") { expressions.append(try parseExpression()) }
        return expressions.count == 1 ? expressions[0] : .sequence(expressions)
    }

    // MARK: - Expressions (Pratt)

    private mutating func parseExpression() throws -> Expression {
        return try parseAssignment()
    }

    private static let assignmentOperators: Set<String> = [
        "=", "+=", "-=", "*=", "/=", "%=", "**=", "&&=", "||=", "??=",
        "&=", "|=", "^=", "<<=", ">>=", ">>>=",
    ]

    /// Assignment is right-associative and below the ternary. The target is a
    /// completed ternary; a following assignment operator makes it an lvalue.
    private mutating func parseAssignment() throws -> Expression {
        // `yield` / `yield*` — a contextual keyword, only inside a generator body.
        if inGenerator, isIdentifier("yield") {
            advance()
            let delegate = matchPunct("*")
            if !delegate, yieldHasNoArgument() { return .yieldExpr(argument: nil, delegate: false) }
            return .yieldExpr(argument: try parseAssignment(), delegate: delegate)
        }
        // An arrow is an assignment-level expression, so it can appear anywhere one is
        // expected — including a ternary branch (`cond ? () => a : b`), which minifiers
        // emit constantly. Detect it here, not only at the comma/expression level.
        if let arrow = try parseArrowIfPresent() { return arrow }
        let target = try parseTernary()
        if case let .punct(op) = current.kind, Self.assignmentOperators.contains(op) {
            advance()
            return .assign(op: op, target: target, value: try parseExpression())
        }
        return target
    }

    /// A bare `yield` has no argument when what follows can't start an expression.
    private func yieldHasNoArgument() -> Bool {
        switch current.kind {
        case .punct(")"), .punct("]"), .punct("}"), .punct(","), .punct(";"), .punct(":"), .eof: return true
        default: return false
        }
    }

    private mutating func parseArrowIfPresent() throws -> Expression? {
        // `async` before an arrow is tracked so the function returns a Promise; the
        // interpreter runs all bodies async, so `await` inside works either way.
        var isAsync = false
        if isIdentifier("async"), arrowAhead(from: position + 1) { advance(); isAsync = true }

        if case .identifier = current.kind, peekPunct(1, "=>") {
            let name = try expectIdentifier("expected parameter name")
            try expectPunct("=>", "expected `=>`")
            return try finishArrow(parameters: [Parameter(name: name)], isAsync: isAsync)
        }
        if checkPunct("("), parenArrowAhead() {
            advance() // consume `(`
            var parameters: [Parameter] = []
            while !checkPunct(")") {
                parameters.append(try parseFunctionParameter())
                if !matchPunct(",") { break }
            }
            try expectPunct(")", "expected `)`")
            try expectPunct("=>", "expected `=>`")
            return try finishArrow(parameters: parameters, isAsync: isAsync)
        }
        return nil
    }

    /// An arrow / method / function-expression parameter: `name`, `name = default`,
    /// `...rest`, or a destructuring `{ … }` / `[ … ]` pattern.
    private mutating func parseFunctionParameter() throws -> Parameter {
        let isRest = matchPunct("...")
        if checkPunct("{") || checkPunct("[") {
            let pattern = try parseBindingPattern()
            var defaultValue: Expression?
            if matchPunct("=") { defaultValue = try parseExpression() }  // `{ a, b } = {}`
            return Parameter(name: "", defaultValue: defaultValue, isRest: isRest, pattern: pattern)
        }
        let name = try expectIdentifier("expected parameter name")
        if matchPunct(":") { _ = try parseType() }
        var defaultValue: Expression?
        if matchPunct("=") { defaultValue = try parseExpression() }
        return Parameter(name: name, defaultValue: defaultValue, isRest: isRest)
    }

    private mutating func finishArrow(parameters: [Parameter], isAsync: Bool) throws -> Expression {
        let saved = inGenerator; inGenerator = false; defer { inGenerator = saved } // yield isn't a keyword in a nested arrow
        if matchPunct("{") {
            return .arrow(parameters: parameters, body: .block(try parseBlockBody()), isAsync: isAsync, isArrow: true)
        }
        return .arrow(parameters: parameters, body: .expression(try parseExpression()), isAsync: isAsync, isArrow: true)
    }

    /// Whether the `(` at the cursor is an arrow parameter list (matching `)` then `=>`).
    private func parenArrowAhead() -> Bool { arrowAhead(from: position) }

    /// Whether an arrow (`ident =>` or `( … ) =>`) begins at token `start`.
    private func arrowAhead(from start: Int) -> Bool {
        if case .identifier = kindAt(start), case .punct("=>") = kindAt(start + 1) { return true }
        guard case .punct("(") = kindAt(start) else { return false }
        var depth = 0
        var i = start
        while i < tokens.count {
            if case let .punct(p) = tokens[i].kind {
                if p == "(" { depth += 1 }
                else if p == ")" {
                    depth -= 1
                    if depth == 0 { if case .punct("=>") = kindAt(i + 1) { return true }; return false }
                }
            }
            i += 1
        }
        return false
    }

    private func kindAt(_ index: Int) -> Token.Kind {
        index >= 0 && index < tokens.count ? tokens[index].kind : .eof
    }

    private mutating func parseTernary() throws -> Expression {
        let condition = try parseBinary(0)
        if matchPunct("?") {
            // Ternary branches are AssignmentExpressions, so `cond ? a = b : c = d`
            // (common in minified code) parses.
            let thenValue = try parseAssignment()
            try expectPunct(":", "expected `:` in ternary")
            let elseValue = try parseAssignment()
            return .ternary(condition: condition, then: thenValue, elseValue: elseValue)
        }
        return condition
    }

    private static let precedence: [String: Int] = [
        "||": 2, "??": 2, "&&": 3,
        "|": 4, "^": 5, "&": 6,
        "==": 7, "!=": 7, "===": 7, "!==": 7,
        "<": 8, "<=": 8, ">": 8, ">=": 8, "instanceof": 8, "in": 8,
        "<<": 9, ">>": 9, ">>>": 9,
        "+": 10, "-": 10,
        "*": 11, "/": 11, "%": 11,
        "**": 13,
    ]

    private mutating func parseBinary(_ minPrecedence: Int) throws -> Expression {
        var left = try parseUnary()
        while true {
            // `instanceof` / `in` are contextual identifier operators (comparison
            // precedence); everything else is punctuation from the table.
            let op: String
            if case let .punct(punct) = current.kind, Self.precedence[punct] != nil {
                op = punct
            } else if case let .identifier(word) = current.kind, word == "instanceof" || word == "in" {
                op = word
            } else { break }
            guard let precedence = Self.precedence[op], precedence >= minPrecedence else { break }
            advance()
            // `**` is right-associative (`2 ** 3 ** 2` is `2 ** (3 ** 2)`); every other
            // binary operator is left-associative. Right-assoc recurses at the same
            // precedence so a following `**` binds into the right operand.
            let right = try parseBinary(op == "**" ? precedence : precedence + 1)
            left = .binary(op: op, left: left, right: right)
        }
        return left
    }

    private mutating func parseUnary() throws -> Expression {
        if isIdentifier("await") {
            advance()
            return .awaitExpr(try parseUnary())
        }
        for word in ["typeof", "void", "delete"] where isIdentifier(word) {
            advance()
            return .unary(op: word, operand: try parseUnary())
        }
        if case let .punct(op) = current.kind, ["!", "-", "+", "~"].contains(op) {
            advance()
            return .unary(op: op, operand: try parseUnary())
        }
        if case let .punct(op) = current.kind, op == "++" || op == "--" {
            advance()
            return .update(op: op, prefix: true, target: try parseUnary())
        }
        return try parsePostfix()
    }

    private mutating func parsePostfix() throws -> Expression {
        var expression = try parsePrimary()
        var hasOptionalLink = false
        while true {
            if matchPunct("?.") {
                // Optional chaining: the base becomes an optional link, and the
                // whole postfix chain is wrapped below so it short-circuits as one.
                hasOptionalLink = true
                let base = Expression.optionalLink(expression)
                if matchPunct("(") {
                    expression = .call(callee: base, arguments: try parseArguments())
                } else if matchPunct("[") {
                    let index = try parseExpression()
                    try expectPunct("]", "expected `]`")
                    expression = .index(object: base, index: index)
                } else {
                    let property = try expectPropertyName("expected property name after `?.`")
                    expression = .member(object: base, property: property)
                }
            } else if matchPunct("(") {
                expression = .call(callee: expression, arguments: try parseArguments())
            } else if matchPunct(".") {
                let property = try expectPropertyName("expected property name")
                expression = .member(object: expression, property: property)
            } else if matchPunct("[") {
                let index = try parseExpression()
                try expectPunct("]", "expected `]`")
                expression = .index(object: expression, index: index)
            } else if case let .templateLiteral(quasis, expressionSources) = current.kind {
                // A template literal right after an expression is a tagged template.
                advance()
                let expressions = try expressionSources.map { try Parser.parseExpressionSource($0) }
                expression = .taggedTemplate(tag: expression, quasis: quasis, expressions: expressions)
            } else {
                break
            }
        }
        let base = hasOptionalLink ? Expression.optionalChain(expression) : expression
        // Postfix `x++` / `x--` binds to the completed lvalue.
        if case let .punct(op) = current.kind, op == "++" || op == "--" {
            advance()
            return .update(op: op, prefix: false, target: base)
        }
        return base
    }

    /// Call arguments after an already-consumed `(`, through the closing `)`.
    private mutating func parseArguments() throws -> [Expression] {
        var arguments: [Expression] = []
        while !checkPunct(")") {
            if matchPunct("...") {
                arguments.append(.spread(try parseExpression())) // f(...args)
            } else {
                arguments.append(try parseExpression())
            }
            if !matchPunct(",") { break }
        }
        try expectPunct(")", "expected `)`")
        return arguments
    }

    /// A `function (…) { … }` expression (optionally named). Params support
    /// default/rest/destructuring; the interpreter treats it as a method-capable
    /// function (dynamic `this`).
    private mutating func parseFunctionExpression(isAsync: Bool = false) throws -> Expression {
        try expectKeyword(.function, "expected `function`")
        let saved = inGenerator; inGenerator = false; defer { inGenerator = saved } // yield isn't a keyword in a nested function expression
        if case .identifier = current.kind { advance() } // optional name
        try expectPunct("(", "expected `(`")
        var parameters: [Parameter] = []
        while !checkPunct(")") {
            parameters.append(try parseFunctionParameter())
            if !matchPunct(",") { break }
        }
        try expectPunct(")", "expected `)`")
        if matchPunct(":") { _ = try parseType() }
        try expectPunct("{", "expected `{`")
        return .arrow(parameters: parameters, body: .block(try parseBlockBody()), isAsync: isAsync, isArrow: false)
    }

    private mutating func parsePrimary() throws -> Expression {
        // `async function () {}` expression.
        if isIdentifier("async"), case .keyword(.function) = peekKind(1) {
            advance()
            return try parseFunctionExpression(isAsync: true)
        }
        let token = current
        switch token.kind {
        case let .number(value): advance(); return .number(value)
        case let .string(value): advance(); return .string(value)
        case let .regex(pattern, flags): advance(); return .regex(pattern: pattern, flags: flags)
        case let .templateLiteral(quasis, expressionSources):
            advance()
            let expressions = try expressionSources.map { try Parser.parseExpressionSource($0) }
            return .templateLiteral(quasis: quasis, expressions: expressions)
        case let .identifier(name): advance(); return .identifier(name)
        case .keyword(.true): advance(); return .boolean(true)
        case .keyword(.false): advance(); return .boolean(false)
        case .keyword(.null): advance(); return .nullLiteral
        case .keyword(.undefined): advance(); return .undefinedLiteral
        case .keyword(.this):
            advance()
            return .thisExpr
        case .keyword(.super):
            advance()
            return .superExpr
        case .keyword(.new):
            advance()
            // The constructor is an identifier, `this`, or a parenthesized expression,
            // plus an optional `.member` / `[index]` chain, stopping before the
            // argument list — `new this.compiler`, `new registry[name]()`,
            // `new (ctorA || ctorB)()` (lodash), `new (getCtor())(x)`.
            var callee: Expression
            var isBareIdentifier: Bool
            if matchPunct("(") {
                callee = try parseCommaSequence()
                try expectPunct(")", "expected `)` after `new (…`")
                isBareIdentifier = false
            } else if matchKeyword(.this) {
                callee = .thisExpr; isBareIdentifier = false
            } else {
                callee = .identifier(try expectIdentifier("expected constructor name")); isBareIdentifier = true
            }
            while true {
                if matchPunct(".") {
                    callee = .member(object: callee, property: try expectPropertyName("expected property name"))
                    isBareIdentifier = false
                } else if matchPunct("[") {
                    let index = try parseExpression()
                    try expectPunct("]", "expected `]`")
                    callee = .index(object: callee, index: index)
                    isBareIdentifier = false
                } else {
                    break
                }
            }
            // `new F(...args)` — spread and trailing commas via the shared arg parser.
            var arguments: [Expression] = []
            if matchPunct("(") { arguments = try parseArguments() }
            // A bare-identifier `new` keeps the legacy node so the workflow
            // interpreter's `new Date()` / `new Error()` path is unchanged.
            if isBareIdentifier, case let .identifier(name) = callee {
                return .newExpr(callee: name, arguments: arguments)
            }
            return .newExprDynamic(callee: callee, arguments: arguments)
        case .keyword(.function):
            return try parseFunctionExpression()
        case .punct("("):
            advance()
            let inner = try parseCommaSequence() // `(a, b)` is a sequence expression
            try expectPunct(")", "expected `)`")
            return inner
        case .punct("["):
            advance()
            var elements: [Expression] = []
            while !checkPunct("]") {
                if checkPunct(",") {
                    elements.append(.undefinedLiteral) // elision / hole: `[1, , 3]`
                } else if matchPunct("...") {
                    elements.append(.spread(try parseExpression()))
                } else {
                    elements.append(try parseExpression())
                }
                if !matchPunct(",") { break }
            }
            try expectPunct("]", "expected `]`")
            return .array(elements)
        case .punct("{"):
            advance()
            var entries: [ObjectEntry] = []
            while !checkPunct("}") {
                if matchPunct("...") {
                    entries.append(ObjectEntry(key: ObjectEntry.spreadKey, value: .spread(try parseExpression())))
                    if !matchPunct(",") { break }
                    continue
                }
                var methodIsAsync = false
                if isIdentifier("async"), peekIsName(1) || peekPunct(1, "["), !peekPunct(1, ":") { methodIsAsync = true; advance() }
                var kind: PropertyKind = .normal
                if isIdentifier("get"), peekIsName(1) || peekPunct(1, "[") { kind = .getter; advance() }
                else if isIdentifier("set"), peekIsName(1) || peekPunct(1, "[") { kind = .setter; advance() }
                // Computed key: `{ [expr]: value }` / `{ [expr]() {} }`.
                if matchPunct("[") {
                    let keyExpression = try parseExpression()
                    try expectPunct("]", "expected `]` after computed key")
                    let value: Expression
                    if checkPunct("(") {
                        value = try parseMethodTail(isAsync: methodIsAsync); if kind == .normal { kind = .method }
                    } else {
                        try expectPunct(":", "expected `:` after computed key")
                        value = try parseExpression()
                    }
                    entries.append(ObjectEntry(key: "", value: value, kind: kind, computedKey: keyExpression))
                    if !matchPunct(",") { break }
                    continue
                }
                let key = try expectPropertyName("expected property name")
                let value: Expression
                if checkPunct("(") {
                    value = try parseMethodTail(isAsync: methodIsAsync)  // { foo() {} } / get x() {} / set x(v) {}
                    if kind == .normal { kind = .method }                // a method binds `this`, unlike an arrow property
                } else if matchPunct(":") {
                    value = try parseExpression()
                } else {
                    value = .identifier(key)               // shorthand { json }
                }
                entries.append(ObjectEntry(key: key, value: value, kind: kind))
                if !matchPunct(",") { break }
            }
            try expectPunct("}", "expected `}`")
            return .object(entries)
        default:
            throw CompilerError.parse("unexpected token in expression", line: token.line, column: token.column)
        }
    }

    // MARK: - Cursor helpers

    private var current: Token { tokens[position] }
    private var isAtEnd: Bool { if case .eof = current.kind { return true }; return false }

    private mutating func advance() { if position < tokens.count - 1 { position += 1 } }

    private func checkPunct(_ value: String) -> Bool {
        if case let .punct(p) = current.kind { return p == value }
        return false
    }

    private func peekPunct(_ offset: Int, _ value: String) -> Bool {
        let position = self.position + offset
        guard position < tokens.count, case let .punct(p) = tokens[position].kind else { return false }
        return p == value
    }

    private mutating func matchPunct(_ value: String) -> Bool {
        if checkPunct(value) { advance(); return true }
        return false
    }

    /// The optional label after `break` / `continue` (`break outer`). ASI forbids a
    /// line break before the label, so an identifier on a later line is a separate
    /// statement, not the label. Consumes and returns the label when present.
    private mutating func parseOptionalJumpLabel(afterLine keywordLine: Int) -> String? {
        guard case let .identifier(name) = current.kind, current.line == keywordLine else { return nil }
        advance()
        return name
    }

    private mutating func matchKeyword(_ keyword: Keyword) -> Bool {
        if case let .keyword(k) = current.kind, k == keyword { advance(); return true }
        return false
    }

    private mutating func expectPunct(_ value: String, _ message: String) throws {
        guard matchPunct(value) else {
            throw CompilerError.parse(message, line: current.line, column: current.column)
        }
    }

    private mutating func expectKeyword(_ keyword: Keyword, _ message: String) throws {
        guard matchKeyword(keyword) else {
            throw CompilerError.parse(message, line: current.line, column: current.column)
        }
    }

    private mutating func expectIdentifier(_ message: String) throws -> String {
        if case let .identifier(name) = current.kind { advance(); return name }
        throw CompilerError.parse(message, line: current.line, column: current.column)
    }

    /// A property or member name: an identifier, a keyword spelling (so `obj.class`
    /// / `{ default: … }` work), or a string literal key.
    private mutating func expectPropertyName(_ message: String) throws -> String {
        switch current.kind {
        case let .identifier(name): advance(); return name
        case let .keyword(keyword): advance(); return keyword.rawValue
        case let .string(value): advance(); return value
        case let .number(value):
            // A numeric key becomes its canonical string form: `{0: …}` is key
            // "0", `{255: …}` is "255", `{1.5: …}` is "1.5" — matching JS.
            advance()
            if value.isFinite, value == value.rounded(), abs(value) < 9_007_199_254_740_992 {
                return String(Int(value))
            }
            return String(value)
        default:
            throw CompilerError.parse(message, line: current.line, column: current.column)
        }
    }

    private func peekKind(_ offset: Int) -> Token.Kind {
        let position = self.position + offset
        return position < tokens.count ? tokens[position].kind : .eof
    }

    private func peekIsIdentifier(_ offset: Int, _ word: String) -> Bool {
        if case let .identifier(name) = peekKind(offset) { return name == word }
        return false
    }

    /// Whether the token at `offset` can start a property name (for distinguishing
    /// `get x()` accessors from a method literally named `get`).
    private func peekIsName(_ offset: Int) -> Bool {
        switch peekKind(offset) {
        case .identifier, .string, .keyword: return true
        default: return false
        }
    }

    private func checkKeyword(_ keyword: Keyword) -> Bool {
        if case let .keyword(k) = current.kind { return k == keyword }
        return false
    }
}
