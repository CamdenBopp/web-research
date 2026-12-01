// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import Testing
@testable import JSToSwiftKit

/// Grammar coverage for the statements and expressions added for the browser
/// rendering tier: loops, switch, try/catch, class/function declarations,
/// assignment, update (`++`), `this`, and dynamic `new`. These assert the parser
/// produces the right AST node — the interpreter that *runs* them lives in
/// BrowserKit.
@Suite("Extended grammar (browser tier)")
struct ParserGrammarTests {
    private func firstStatement(_ source: String) throws -> Statement {
        let statements = try Parser.parseStatements(source)
        return try #require(statements.first)
    }

    // MARK: Number literals

    @Test("scientific-notation and radix number literals lex and parse")
    func numberLiterals() throws {
        func number(_ source: String) throws -> Double {
            guard case let .number(value) = try Parser.parseExpressionSource(source) else {
                Issue.record("expected a number literal for \(source)"); return .nan
            }
            return value
        }
        #expect(try number("1e3") == 1000)
        #expect(try number("6.022e23") == 6.022e23)
        #expect(try number("2.5e-3") == 0.0025)
        #expect(try number("1E4") == 10000)
        #expect(try number("0xFF") == 255)
        #expect(try number("0b1010") == 10)
        #expect(try number("0o17") == 15)
    }

    // MARK: Loops

    @Test("C-style for loop parses to forC with all three heads")
    func forC() throws {
        guard case let .forC(initializer, condition, update, body) =
            try firstStatement("for (let i = 0; i < 10; i++) { total += i; }")
        else { Issue.record("expected forC"); return }
        #expect(initializer.count == 1)
        #expect(condition != nil)
        #expect(update != nil)
        #expect(body.count == 1)
    }

    @Test("for-of parses to forOf with its binding kind")
    func forOf() throws {
        guard case let .forOf(declareKind, target, _, _) =
            try firstStatement("for (const x of items) { use(x); }")
        else { Issue.record("expected forOf"); return }
        #expect(declareKind == .const)
        #expect(target == .identifier(name: "x", defaultValue: nil))
    }

    @Test("for-in parses to forIn")
    func forIn() throws {
        guard case let .forIn(_, target, _, _) =
            try firstStatement("for (let key in object) { count++; }")
        else { Issue.record("expected forIn"); return }
        #expect(target == .identifier(name: "key", defaultValue: nil))
    }

    @Test("while and do-while parse to their own nodes")
    func whileLoops() throws {
        guard case .whileStmt = try firstStatement("while (running) { step(); }")
        else { Issue.record("expected whileStmt"); return }
        guard case .doWhile = try firstStatement("do { step(); } while (running);")
        else { Issue.record("expected doWhile"); return }
    }

    @Test("break and continue parse as statements with no label")
    func breakContinue() throws {
        guard case .whileStmt(_, let body) =
            try firstStatement("while (true) { if (done) { break; } continue; }")
        else { Issue.record("expected whileStmt"); return }
        #expect(body.count == 2)
        guard case .continueStmt(let label) = body.last else {
            Issue.record("expected a trailing continue"); return
        }
        #expect(label == nil)
    }

    @Test("labeled loop and labeled break/continue carry the label")
    func labeledStatements() throws {
        guard case let .labeled(label, body) =
            try firstStatement("outer: for (;;) { if (a) break outer; if (b) continue outer; }")
        else { Issue.record("expected a labeled statement"); return }
        #expect(label == "outer")
        guard case let .forC(_, _, _, loopBody) = body else { Issue.record("expected forC body"); return }
        // The two `if`s hold `break outer` / `continue outer`.
        guard case let .ifStmt(_, breakThen, _) = loopBody.first,
              case .breakStmt(let breakLabel) = breakThen.first else {
            Issue.record("expected break outer"); return
        }
        #expect(breakLabel == "outer")
        guard case let .ifStmt(_, continueThen, _) = loopBody.last,
              case .continueStmt(let continueLabel) = continueThen.first else {
            Issue.record("expected continue outer"); return
        }
        #expect(continueLabel == "outer")
    }

    @Test("a line break before a jump label ends the statement (ASI)")
    func labelRespectsASI() throws {
        // `break` then a newline then an identifier: the identifier is a *separate*
        // statement, not a label — otherwise ASI would be violated.
        let statements = try Parser.parseStatements("while (x) { break\n done() }")
        guard case .whileStmt(_, let body) = statements.first else {
            Issue.record("expected whileStmt"); return
        }
        guard case .breakStmt(let label) = body.first else { Issue.record("expected break"); return }
        #expect(label == nil) // `done` on the next line is not consumed as a label
        #expect(body.count == 2) // break; done()
    }

    // MARK: Switch / try

    @Test("switch parses cases and a default clause")
    func switchStatement() throws {
        let source = """
        switch (kind) {
            case 'a': handleA(); break;
            case 'b': handleB(); break;
            default: handleOther();
        }
        """
        guard case let .switchStmt(_, cases, defaultBody) = try firstStatement(source)
        else { Issue.record("expected switchStmt"); return }
        #expect(cases.count == 2)
        #expect(defaultBody != nil)
    }

    @Test("switch subject accepts a comma sequence")
    func switchSequenceSubject() throws {
        // Minifiers fold a side effect into the switch head: `switch (a = {}, f) { … }`
        // (mithril does exactly this). The subject must parse as a full sequence.
        guard case let .switchStmt(subject, cases, _) =
            try firstStatement("switch (n.state = {}, f) { case 1: g(); break; }")
        else { Issue.record("expected switchStmt"); return }
        guard case .sequence = subject else { Issue.record("expected a sequence subject, got \(subject)"); return }
        #expect(cases.count == 1)
    }

    @Test("try/catch/finally parses with a catch binding")
    func tryCatchFinally() throws {
        let source = "try { risky(); } catch (e) { report(e); } finally { cleanup(); }"
        guard case let .tryStmt(_, catchName, catchBody, finallyBody) = try firstStatement(source)
        else { Issue.record("expected tryStmt"); return }
        #expect(catchName == "e")
        #expect(catchBody != nil)
        #expect(finallyBody != nil)
    }

    @Test("try requires a catch or finally")
    func tryNeedsHandler() {
        #expect(throws: (any Error).self) { try Parser.parseStatements("try { risky(); }") }
    }

    // MARK: Declarations

    @Test("a named function at statement position is a declaration")
    func functionDeclaration() throws {
        guard case let .functionDecl(decl) = try firstStatement("function greet(name) { return name; }")
        else { Issue.record("expected functionDecl"); return }
        #expect(decl.name == "greet")
        #expect(decl.parameters.count == 1)
    }

    @Test("class parses constructor, method, and field members")
    func classDeclaration() throws {
        let source = """
        class Counter {
            count = 0;
            constructor(start) { this.count = start; }
            increment() { this.count++; }
            static make() { return new Counter(0); }
        }
        """
        guard case let .classDecl(decl) = try firstStatement(source)
        else { Issue.record("expected classDecl"); return }
        #expect(decl.name == "Counter")
        #expect(decl.members.count == 4)
        // The static member is flagged.
        let hasStatic = decl.members.contains {
            if case .method(_, true, _, _, _, _, _) = $0 { return true }; return false
        }
        #expect(hasStatic)
    }

    @Test("computed class member names carry a key expression")
    func computedClassMember() throws {
        guard case let .classDecl(decl) = try firstStatement("class C { [k]() { return 1; } [K] = 2; }")
        else { Issue.record("expected classDecl"); return }
        #expect(decl.members.count == 2)
        guard case let .method(_, _, _, _, _, _, methodKey) = decl.members[0], methodKey != nil else {
            Issue.record("expected a computed method key"); return
        }
        guard case let .field(_, _, _, fieldKey) = decl.members[1], fieldKey != nil else {
            Issue.record("expected a computed field key"); return
        }
    }

    @Test("private class fields and methods lex and parse as # names")
    func privateClassMembers() throws {
        let source = """
        class A {
            #x = 42;
            #bump() { this.#x++; return this.#x; }
            run() { return this.#bump(); }
        }
        """
        guard case let .classDecl(decl) = try firstStatement(source)
        else { Issue.record("expected classDecl"); return }
        #expect(decl.members.count == 3)
        // The private field keeps its `#` in the member name.
        let hasPrivateField = decl.members.contains {
            if case let .field(name, _, _, _) = $0 { return name == "#x" }; return false
        }
        #expect(hasPrivateField)
    }

    // MARK: Assignment / update

    @Test("plain and compound assignment carry the operator")
    func assignment() throws {
        guard case let .expression(.assign(op1, _, _)) = try firstStatement("x = 1;")
        else { Issue.record("expected assign ="); return }
        #expect(op1 == "=")
        guard case let .expression(.assign(op2, _, _)) = try firstStatement("total += amount;")
        else { Issue.record("expected assign +="); return }
        #expect(op2 == "+=")
        guard case let .expression(.assign(op3, _, _)) = try firstStatement("cache ??= {};")
        else { Issue.record("expected assign ??="); return }
        #expect(op3 == "??=")
    }

    @Test("generator declaration and yield / yield* parse")
    func generatorAndYield() throws {
        guard case let .functionDecl(decl) = try firstStatement("function* g() { yield 1; yield* xs; }")
        else { Issue.record("expected a function declaration"); return }
        #expect(decl.isGenerator == true)
        #expect(decl.body.count == 2)
        guard case .expression(.yieldExpr(_, false)) = decl.body.first
        else { Issue.record("expected a plain yield first"); return }
        guard case .expression(.yieldExpr(_, true)) = decl.body[1]
        else { Issue.record("expected a yield* second"); return }
        // `yield` outside a generator is a plain identifier, not a keyword.
        guard case .expression(.assign(_, _, _)) = try firstStatement("yield = 5;")
        else { Issue.record("expected yield to be an assignable identifier here"); return }
    }

    @Test("numeric object-literal keys parse to canonical string keys")
    func numericObjectKeys() throws {
        // `{0: …}` used to fail with "expected property name"; keys are now the
        // number's canonical string form, matching JS.
        guard case let .expression(.object(entries)) = try firstStatement("({0: 'a', 200: 'ok', 1.5: 'x'});")
        else { Issue.record("expected an object literal"); return }
        #expect(entries.map(\.key) == ["0", "200", "1.5"])
    }

    @Test("comma/sequence operator, empty statement, return-sequence, ternary assignment")
    func minifierGrammar() throws {
        // The comma operator in a parenthesized/expression position.
        guard case .expression(.sequence(let parts)) = try firstStatement("(a, b, c);")
        else { Issue.record("expected a sequence"); return }
        #expect(parts.count == 3)
        // An empty statement (`;`) parses to an empty block, so `if (x) ; else …` works.
        guard case .block(let body) = try firstStatement(";") else { Issue.record("expected empty block"); return }
        #expect(body.isEmpty)
        // return with a sequence.
        guard case .returnStmt(.sequence?) = try firstStatement("return a, b;") else { Issue.record("expected return of a sequence"); return }
        // Assignment in a ternary branch.
        guard case .expression(.ternary(_, .assign, .assign)) = try firstStatement("c ? a = 1 : b = 2;")
        else { Issue.record("expected ternary with assignment branches"); return }
    }

    @Test("spread in a call argument list parses to a spread argument")
    func spreadArgument() throws {
        // `...` in an argument list previously errored; it now parses like the
        // array-literal form. The interpreter that expands it lives in BrowserKit;
        // here we just pin the AST shape.
        guard case let .expression(.call(_, arguments)) = try firstStatement("f(a, ...rest, b);")
        else { Issue.record("expected a call expression"); return }
        #expect(arguments.count == 3)
        guard case .spread = arguments[1] else { Issue.record("expected argument 1 to be a spread"); return }
        // A leading spread parses too.
        guard case let .expression(.call(_, leading)) = try firstStatement("Math.max(...xs);")
        else { Issue.record("expected a call expression"); return }
        guard case .spread = leading.first else { Issue.record("expected a leading spread argument"); return }
    }

    @Test("spread in a new expression's argument list parses")
    func spreadInNew() throws {
        // `new F(...args)` — the new-argument parser must accept spread like calls.
        guard case let .expression(newExpr) = try firstStatement("new Foo(a, ...args);")
        else { Issue.record("expected an expression statement"); return }
        let arguments: [JSToSwiftKit.Expression]
        switch newExpr {
        case let .newExpr(_, args): arguments = args
        case let .newExprDynamic(_, args): arguments = args
        default: Issue.record("expected a new expression, got \(newExpr)"); return
        }
        #expect(arguments.count == 2)
        guard case .spread = arguments[1] else { Issue.record("expected argument 1 to be a spread"); return }
    }

    @Test("an array literal with an elision parses the hole as undefined")
    func arrayElision() throws {
        // `[1, , 3]` — the hole becomes an undefined element, so length is 3.
        guard case let .expression(.array(elements)) = try firstStatement("[1, , 3];")
        else { Issue.record("expected an array literal"); return }
        #expect(elements.count == 3)
        guard case .undefinedLiteral = elements[1] else { Issue.record("expected the hole to be undefinedLiteral"); return }
    }

    @Test("member and index targets are lvalues")
    func assignmentTargets() throws {
        guard case .expression(.assign(_, .member, _)) = try firstStatement("obj.title = 'hi';")
        else { Issue.record("expected member assign target"); return }
        guard case .expression(.assign(_, .index, _)) = try firstStatement("arr[0] = 9;")
        else { Issue.record("expected index assign target"); return }
    }

    @Test("prefix and postfix ++ produce update with the right position")
    func updateExpressions() throws {
        guard case let .expression(.update(_, prefix, _)) = try firstStatement("++i;")
        else { Issue.record("expected prefix update"); return }
        #expect(prefix == true)
        guard case let .expression(.update(_, postfix, _)) = try firstStatement("i++;")
        else { Issue.record("expected postfix update"); return }
        #expect(postfix == false)
    }

    // MARK: this / new / typeof / keyword names

    @Test("this parses to thisExpr")
    func thisExpression() throws {
        guard case .expression(.member(.thisExpr, "value")) = try firstStatement("this.value;")
        else { Issue.record("expected this.value"); return }
    }

    @Test("bare new keeps the legacy node; a member callee is dynamic")
    func newForms() throws {
        // Bare identifier keeps `.newExpr` so the workflow interpreter is unchanged.
        guard case .expression(.newExpr("Widget", _)) = try firstStatement("new Widget(1);")
        else { Issue.record("expected legacy newExpr"); return }
        // A member-access callee becomes the dynamic form.
        guard case .expression(.newExprDynamic(.member, _)) = try firstStatement("new lib.Widget();")
        else { Issue.record("expected newExprDynamic"); return }
        // `new this.compiler` — a `this`-member callee with no argument parens
        // (Handlebars does this). The callee is `this.compiler`.
        guard case .expression(.newExprDynamic(.member(.thisExpr, "compiler"), _)) =
            try firstStatement("new this.compiler;")
        else { Issue.record("expected new this.compiler"); return }
        // `new registry[name]()` — an index callee.
        guard case .expression(.newExprDynamic(.index, _)) = try firstStatement("new registry[name]();")
        else { Issue.record("expected new with an index callee"); return }
        // `new (ctorA || ctorB)()` — a parenthesized-expression callee (lodash).
        guard case .expression(.newExprDynamic(.binary("||", _, _), _)) = try firstStatement("new (a || b)();")
        else { Issue.record("expected new with a parenthesized callee"); return }
    }

    @Test("exponentiation is right-associative")
    func exponentiationRightAssociative() throws {
        // `2 ** 3 ** 2` must parse as `2 ** (3 ** 2)`, i.e. the right operand is itself
        // a `**` — unlike `-` / `/`, which are left-associative.
        guard case let .binary("**", _, rightExpr) = try Parser.parseExpressionSource("2 ** 3 ** 2")
        else { Issue.record("expected a ** expression"); return }
        guard case .binary("**", _, _) = rightExpr else {
            Issue.record("expected the right operand to be a nested **, got \(rightExpr)"); return
        }
        // `a - b - c` stays left-associative: the *left* operand is the nested op.
        guard case let .binary("-", leftExpr, _) = try Parser.parseExpressionSource("9 - 3 - 2")
        else { Issue.record("expected a - expression"); return }
        guard case .binary("-", _, _) = leftExpr else { Issue.record("expected left-nested -"); return }
    }

    @Test("typeof parses as a unary operator")
    func typeofOperator() throws {
        guard case .expression(.unary("typeof", _)) = try firstStatement("typeof window;")
        else { Issue.record("expected typeof unary"); return }
    }

    @Test("reserved words are allowed as property names and object keys")
    func keywordPropertyNames() throws {
        // `.default` / `.class` after a dot must not choke on the keyword.
        guard case .expression(.member(_, "default")) = try firstStatement("mod.default;")
        else { Issue.record("expected member .default"); return }
        guard case let .expression(.object(entries)) = try firstStatement("({ class: 'a', default: 'b' });")
        else { Issue.record("expected object literal"); return }
        #expect(entries.contains { $0.key == "default" })
    }

    // MARK: Round 2 grammar — extends/super, destructuring, params, accessors

    @Test("class extends records the superclass; super parses")
    func classExtends() throws {
        let source = """
        class Widget extends HTMLElement {
            constructor() { super(); this.ready = true; }
            connectedCallback() { this.innerHTML = '<p>hi</p>'; }
        }
        """
        guard case let .classDecl(decl) = try firstStatement(source) else { Issue.record("expected classDecl"); return }
        #expect(decl.superName == "HTMLElement")
        #expect(decl.members.count == 2)
    }

    @Test("object destructuring binds named and renamed properties with a default")
    func objectDestructuring() throws {
        guard case let .destructuring(kind, pattern, value) =
            try firstStatement("const { title, body: text, count = 0 } = data;")
        else { Issue.record("expected destructuring"); return }
        #expect(kind == .const)
        #expect(value != nil)
        guard case let .object(properties, _) = pattern else { Issue.record("expected object pattern"); return }
        #expect(properties.map(\.key) == ["title", "body", "count"])
    }

    @Test("array destructuring with a rest element")
    func arrayDestructuring() throws {
        guard case let .destructuring(_, pattern, _) = try firstStatement("const [first, , third, ...rest] = items;")
        else { Issue.record("expected destructuring"); return }
        guard case let .array(elements, rest) = pattern else { Issue.record("expected array pattern"); return }
        #expect(elements.count == 3)      // first, hole, third
        #expect(rest != nil)
    }

    @Test("default and rest parameters parse on a function declaration")
    func defaultAndRestParams() throws {
        let statements = try Parser.parseStatements("function f(a, b = 2, ...rest) { return a; }")
        guard case let .functionDecl(decl) = statements.first else { Issue.record("expected functionDecl"); return }
        #expect(decl.parameters.count == 3)
        #expect(decl.parameters[1].defaultValue != nil)
        #expect(decl.parameters[2].isRest)
    }

    @Test("destructuring parameter on a function declaration")
    func destructuringParameterOnDeclaration() throws {
        let statements = try Parser.parseStatements("function dr({ name: n }, [first]) { return n; }")
        guard case let .functionDecl(decl) = statements.first else { Issue.record("expected functionDecl"); return }
        #expect(decl.parameters.count == 2)
        guard case .object = decl.parameters[0].pattern else { Issue.record("expected an object pattern param"); return }
        guard case .array = decl.parameters[1].pattern else { Issue.record("expected an array pattern param"); return }
    }

    @Test("an arrow function parses as a ternary branch")
    func arrowInTernaryBranch() throws {
        // `cond ? () => a : b` — an arrow is an assignment-level expression, so it is
        // valid in a ternary branch (minifiers emit this constantly).
        guard case let .variable(_, _, _, value) =
            try firstStatement("var r = typeof t != 'function' ? () => t : t;")
        else { Issue.record("expected a variable declaration"); return }
        guard case let .ternary(_, thenValue, _)? = value else { Issue.record("expected a ternary value"); return }
        guard case .arrow = thenValue else { Issue.record("expected the consequent to be an arrow, got \(thenValue)"); return }
    }

    @Test("object literal getter and method shorthand carry their kind")
    func objectAccessors() throws {
        guard case let .expression(.object(entries)) =
            try firstStatement("({ get total() { return 1; }, render() { return 2; }, name: 'x' });")
        else { Issue.record("expected object literal"); return }
        #expect(entries.first { $0.key == "total" }?.kind == .getter)
        #expect(entries.first { $0.key == "render" }?.kind == .method) // shorthand method binds `this`
        #expect(entries.first { $0.key == "name" }?.kind == .normal)
    }

    // MARK: A realistic bootstrap snippet parses end to end

    @Test("a mixed real-world script parses without error")
    func mixedScript() throws {
        let source = """
        function render(data) {
            const list = document.getElementById('list');
            let html = '';
            for (const item of data.items) {
                html += '<li>' + item.name + '</li>';
            }
            list.innerHTML = html;
            try {
                window.dispatchEvent('ready');
            } catch (err) {
                console.error(err);
            }
        }
        render(window.__STATE__);
        """
        let statements = try Parser.parseStatements(source)
        #expect(statements.count == 2) // the function declaration + the call
    }
}
