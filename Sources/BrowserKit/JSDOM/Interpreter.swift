// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  Interpreter.swift
//  BrowserKit — JSDOM tier
//
//  A Swift-native tree-walking interpreter over jstoswift's (extended) AST. It
//  runs a useful subset of real JavaScript — loops, assignment, closures, `this`,
//  classes, try/catch — against reference-semantic values, so it can mutate a
//  DOM. No JavaScriptCore is linked. Evaluation is async so `fetch`/timers and a
//  bounded event loop fit naturally. Unsupported constructs fail loud.
//

import Foundation
import JSToSwiftKit

/// `Expression` is exported by more than one dependency; across the BrowserKit
/// module it always means the jstoswift AST node. No BrowserKit code refers to the
/// other one, so this single module-wide alias is safe.
typealias Expression = JSToSwiftKit.Expression

// MARK: - Scopes

/// A lexical scope with a parent chain. A function-invocation scope also carries
/// the `this` binding; block and arrow scopes leave it nil so `this` is lexical.
final class Scope {
    private var vars: [String: JSValue] = [:]
    let parent: Scope?
    var thisBinding: JSValue?
    /// True for a function-invocation scope and the global scope: the target for
    /// hoisted `var` bindings. Block, loop, `if`, `catch`, and switch scopes are not,
    /// so a `var` inside them still lands in the enclosing function (JS semantics).
    var isFunctionScope = false
    /// Set on a class body's scope so `super(...)` / `super.method()` in its methods
    /// resolve to the base class.
    var superConstructor: JSFunction?
    var superPrototype: JSObject?
    /// Set on an ES-module scope: collects `export`s, and the module's own URL for
    /// resolving relative `import` specifiers.
    var moduleExports: [String: JSValue]?
    var moduleBaseURL: URL?

    init(parent: Scope?) { self.parent = parent }

    func lookup(_ name: String) -> JSValue? {
        vars[name] ?? parent?.lookup(name)
    }

    func declare(_ name: String, _ value: JSValue) { vars[name] = value }

    /// Whether this scope binds `name` directly (not via the parent chain).
    func hasLocal(_ name: String) -> Bool { vars[name] != nil }

    /// The nearest enclosing function or global scope — where `var` bindings live.
    func functionScope() -> Scope {
        var scope = self
        while !scope.isFunctionScope, let parent = scope.parent { scope = parent }
        return scope
    }

    /// Assigns to the nearest scope that already binds `name`; returns false if
    /// none does (the caller then creates a global, matching sloppy-mode JS).
    func assignExisting(_ name: String, _ value: JSValue) -> Bool {
        if vars[name] != nil { vars[name] = value; return true }
        return parent?.assignExisting(name, value) ?? false
    }

    func currentThis() -> JSValue {
        thisBinding ?? parent?.currentThis() ?? .undefined
    }

    func lookupSuperConstructor() -> JSFunction? { superConstructor ?? parent?.lookupSuperConstructor() }
    func lookupSuperPrototype() -> JSObject? { superPrototype ?? parent?.lookupSuperPrototype() }

    /// Base URL of the enclosing module (for resolving relative `import`s).
    func moduleURL() -> URL? { moduleBaseURL ?? parent?.moduleURL() }

    /// Records a module `export` on the nearest module scope.
    func recordExport(_ name: String, _ value: JSValue) {
        if moduleExports != nil { moduleExports?[name] = value } else { parent?.recordExport(name, value) }
    }

    /// This scope's own bindings (used to mirror globals onto `window`).
    var bindings: [String: JSValue] { vars }

    /// The root scope (walk to the top), where sloppy globals land.
    var root: Scope {
        var scope = self
        while let parent = scope.parent { scope = parent }
        return scope
    }
}

// MARK: - Control-flow signals

private struct ReturnSignal: Error { let value: JSValue }
/// A `break` — `label` targets an enclosing labeled statement; nil means the
/// innermost loop or switch.
private struct BreakSignal: Error {
    var label: String? = nil
    /// True when this signal is handled by a loop carrying `loopLabel`: an
    /// unlabeled break stops the innermost loop, a labeled one only its target.
    func targets(_ loopLabel: String?) -> Bool { label == nil || label == loopLabel }
}
/// A `continue` — `label` targets an enclosing labeled loop; nil means the
/// innermost loop.
private struct ContinueSignal: Error {
    var label: String? = nil
    func targets(_ loopLabel: String?) -> Bool { label == nil || label == loopLabel }
}
/// A JS `throw` — carries the thrown value so `catch (e)` can bind it. `stack`
/// accumulates the names of the function frames the throw unwinds through
/// (innermost first), so an uncaught error can name where it came from — the only
/// way to locate a failure like "`i` is not a function" in a minified bundle.
struct JSThrow: Error { let value: JSValue; var stack: [String] = [] }
/// Raised by an `optionalLink` whose base is nullish; caught by `optionalChain`.
private struct OptionalShortCircuit: Error {}

// MARK: - Interpreter

final class JSInterpreter {
    let globalScope: Scope
    let globalObject: JSObject
    var limits: EvaluationLimits

    /// DOM/window state, installed by the renderer (nil for pure-JS embedding).
    var dom: DOMEnvironment?
    /// The HTTP seam for `fetch`/XHR (nil = network denied).
    var transport: (any HTTPTransport)?

    /// Diagnostics recorded during a run (unsupported constructs, caught throws
    /// at the top level). Surfaced to the caller; never fabricated content.
    private(set) var diagnostics: [String] = []

    private var steps = 0
    private var startTime = Date()
    /// Current nested user-function call depth (guards the native stack).
    private var callDepth = 0
    /// Active generator invocations' yield collectors (a stack, so a generator that
    /// calls another generator nests correctly). `yield` appends to the top. Runs
    /// eagerly: calling a generator materializes all its yields into an array — enough
    /// for the `[...gen()]` / `for…of gen()` render patterns, not lazy/infinite ones.
    private var yieldSinks: [[JSValue]] = []
    /// Upper bound on a single string/array allocation (chars or elements). A
    /// hostile `'x'.repeat(1e12)` / `new Array(1e12)` would OOM, and `Int(1e300)`
    /// traps; requests past this fail loud with a RangeError instead.
    static let maxAllocation = 20_000_000

    /// Builds an Error-shaped value from an internal `"Name: message"` string, so a
    /// thrown internal error behaves like a real one: `e.message`, `e.name`, and
    /// `String(e)` all work (bare strings gave `e.message === undefined`).
    static func jsError(_ text: String) -> JSValue {
        let name: String, message: String
        if let range = text.range(of: ": ") {
            name = String(text[..<range.lowerBound]); message = String(text[range.upperBound...])
        } else {
            name = "Error"; message = text
        }
        let object = JSObject(className: name)
        object.properties["name"] = .string(name)
        object.properties["message"] = .string(message)
        object.properties["stack"] = .string(text)
        return .object(object)
    }

    // Event-loop queues (drained by JSRenderer in the DOM tier).
    var microtasks: [() async throws -> Void] = []
    var macrotasks: [(id: Int, delay: Double, task: () async throws -> Void)] = []
    /// Monotonic timer id; `clearTimeout`/`clearInterval` cancel by it so a
    /// debounced callback doesn't fire (and burn the loop budget) after cancel.
    private var timerSeq = 0
    var cancelledTimers: Set<Int> = []
    /// Queues a macrotask and returns its cancellable id (what setTimeout returns).
    @discardableResult
    func scheduleMacrotask(delay: Double, task: @escaping () async throws -> Void) -> Int {
        timerSeq += 1
        macrotasks.append((id: timerSeq, delay: delay, task: task))
        return timerSeq
    }
    var networkCalls = 0
    /// Rejected promises with no handler yet. A fire-and-forget async call that
    /// throws lands here; whatever is still unhandled after the loop drains is
    /// reported (so a silent rejection becomes a diagnostic, never nothing).
    var unhandledRejections: [ObjectIdentifier: JSValue] = [:]
    /// `lastIndex` per global/sticky regex (keyed by the shared NSRegularExpression
    /// instance), so `while ((m = re.exec(str)))` advances and terminates.
    var regexLastIndex: [ObjectIdentifier: Int] = [:]

    init(limits: EvaluationLimits = .default) {
        self.limits = limits
        self.globalObject = JSObject(className: "global")
        self.globalScope = Scope(parent: nil)
        self.globalScope.thisBinding = .object(globalObject)
        self.globalScope.isFunctionScope = true // top-level `var`s hoist here
        installIntrinsics()
    }

    func note(_ message: String) {
        if diagnostics.count < 50, !diagnostics.contains(message) { diagnostics.append(message) }
    }

    func resetClock() { startTime = Date() }

    private func tick() throws {
        steps += 1
        if steps > limits.maxSteps {
            throw EvaluationLimitExceeded(reason: "step budget (\(limits.maxSteps))")
        }
        if steps & 0xFFF == 0, Date().timeIntervalSince(startTime) > limits.maxDuration {
            throw EvaluationLimitExceeded(reason: "time budget (\(limits.maxDuration)s)")
        }
    }

    // MARK: Program / block execution

    /// Runs a top-level script. Uncaught JS throws and unsupported constructs are
    /// recorded as diagnostics rather than aborting the whole render.
    func runScript(_ statements: [Statement]) async {
        do {
            hoistVars(in: statements, into: globalScope)
            try await execStatements(statements, globalScope)
        } catch let signal as ReturnSignal {
            _ = signal // a bare top-level return is harmless
        } catch let thrown as JSThrow {
            note("uncaught: \(describeThrow(thrown))")
        } catch let limit as EvaluationLimitExceeded {
            note(limit.description)
        } catch let parse as CompilerError {
            note("\(parse)")
        } catch is BreakSignal {} catch is ContinueSignal {} catch is OptionalShortCircuit {
        } catch {
            note("script error: \(error)")
        }
    }

    /// Runs a program for its completion value (what `eval` returns): the value of
    /// the final expression statement, or undefined. Hoists like a normal run.
    func evalProgramValue(_ statements: [Statement], _ scope: Scope) async throws -> JSValue {
        hoistVars(in: statements, into: scope)
        guard case let .expression(finalExpr)? = statements.last else {
            try await execStatements(statements, scope)
            return .undefined
        }
        try await execStatements(Array(statements.dropLast()), scope)
        return try await eval(finalExpr, scope)
    }

    /// Executes statements in `scope`, hoisting function declarations first.
    func execStatements(_ statements: [Statement], _ scope: Scope) async throws {
        for statement in statements {
            if case let .functionDecl(decl) = statement {
                scope.declare(decl.name, .function(makeFunction(name: decl.name,
                                                                parameters: decl.parameters,
                                                                body: .block(decl.body),
                                                                defScope: scope, isArrow: false, isAsync: decl.isAsync,
                                                                isGenerator: decl.isGenerator)))
            }
        }
        for statement in statements { try await exec(statement, scope) }
    }

    /// `label` is the name of an enclosing labeled statement when this call runs a
    /// labeled statement's body, so a loop can match `break label` / `continue label`
    /// against its own label. It is nil for every other statement.
    private func exec(_ statement: Statement, _ scope: Scope, label: String? = nil) async throws {
        try tick()
        switch statement {
        case let .returnStmt(expression):
            throw ReturnSignal(value: expression != nil ? try await eval(expression!, scope) : .undefined)

        case let .expression(expression):
            _ = try await eval(expression, scope)

        case let .variable(kind, name, _, value):
            // `var` binds in the enclosing function scope (hoisted); `let`/`const`
            // bind in the current block. A bare `var x;` must not clobber a value the
            // hoisted binding already holds.
            let target = kind == .varKind ? scope.functionScope() : scope
            if let value {
                target.declare(name, try await eval(value, scope))
            } else if kind != .varKind || !target.hasLocal(name) {
                target.declare(name, .undefined)
            }

        case let .ifStmt(condition, thenBody, elseBody):
            if try await eval(condition, scope).toBoolean {
                try await execStatements(thenBody, Scope(parent: scope))
            } else if let elseBody {
                try await execStatements(elseBody, Scope(parent: scope))
            }

        case let .throwStmt(expression):
            throw JSThrow(value: try await eval(expression, scope))

        case let .block(body):
            try await execStatements(body, Scope(parent: scope))

        case let .whileStmt(condition, body):
            while try await eval(condition, scope).toBoolean {
                try tick()
                do { try await execStatements(body, Scope(parent: scope)) }
                catch let s as ContinueSignal where s.targets(label) {}
                catch let s as BreakSignal where s.targets(label) { break }
            }

        case let .doWhile(body, condition):
            repeat {
                try tick()
                do { try await execStatements(body, Scope(parent: scope)) }
                catch let s as ContinueSignal where s.targets(label) {}
                catch let s as BreakSignal where s.targets(label) { break }
            } while try await eval(condition, scope).toBoolean

        case let .forC(initializer, condition, update, body):
            let loopScope = Scope(parent: scope)
            for declaration in initializer { try await exec(declaration, loopScope) }
            // `let`/`const` loop variables get a fresh binding per iteration, so a
            // closure made in the body captures that iteration's value, not the final
            // one (`for (let i…) fns.push(() => i)` yields 0,1,2). `var` is function-
            // scoped and shares one binding, so it uses the loop scope directly.
            let perIteration = Self.perIterationBindingNames(initializer)
            var iterationScope = perIteration.isEmpty ? loopScope
                : copyIterationScope(perIteration, from: loopScope, parent: scope)
            while true {
                if let condition {
                    let keepGoing = try await eval(condition, iterationScope).toBoolean
                    if !keepGoing { break }
                }
                try tick()
                do { try await execStatements(body, Scope(parent: iterationScope)) }
                catch let s as ContinueSignal where s.targets(label) {}
                catch let s as BreakSignal where s.targets(label) { break }
                if !perIteration.isEmpty {
                    iterationScope = copyIterationScope(perIteration, from: iterationScope, parent: scope)
                }
                if let update { _ = try await eval(update, iterationScope) }
            }

        case let .forOf(declareKind, target, iterable, body):
            let items = try await iterate(eval(iterable, scope))
            for element in items {
                try tick()
                let iterationScope = Scope(parent: scope)
                try await bindLoopTarget(target, element, declareKind, iterationScope, scope)
                do { try await execStatements(body, iterationScope) }
                catch let s as ContinueSignal where s.targets(label) {}
                catch let s as BreakSignal where s.targets(label) { break }
            }

        case let .forIn(declareKind, target, object, body):
            let keys = try await enumerationKeys(eval(object, scope))
            for key in keys {
                try tick()
                let iterationScope = Scope(parent: scope)
                try await bindLoopTarget(target, .string(key), declareKind, iterationScope, scope)
                do { try await execStatements(body, iterationScope) }
                catch let s as ContinueSignal where s.targets(label) {}
                catch let s as BreakSignal where s.targets(label) { break }
            }

        case let .switchStmt(subject, cases, defaultBody):
            try await execSwitch(subject, cases, defaultBody, scope)

        case let .breakStmt(target):
            throw BreakSignal(label: target)

        case let .continueStmt(target):
            throw ContinueSignal(label: target)

        case let .labeled(name, body):
            // Run the labeled body with its label active so an enclosed loop can
            // match `break name` / `continue name`. For a labeled non-loop (a block
            // or `if`), the loop never sees the signal, so catch a matching `break`
            // here as the backstop.
            do { try await exec(body, scope, label: name) }
            catch let s as BreakSignal where s.label == name {}

        case let .tryStmt(body, catchName, catchBody, finallyBody):
            try await execTry(body, catchName, catchBody, finallyBody, scope)

        case let .functionDecl(decl):
            // Already hoisted by execStatements; keep the binding fresh.
            scope.declare(decl.name, .function(makeFunction(name: decl.name,
                                                            parameters: decl.parameters,
                                                            body: .block(decl.body),
                                                            defScope: scope, isArrow: false, isAsync: decl.isAsync,
                                                            isGenerator: decl.isGenerator)))

        case let .classDecl(decl):
            scope.declare(decl.name, .function(try await makeClass(decl, scope)))

        case let .destructuring(kind, pattern, value):
            let source = value != nil ? try await eval(value!, scope) : .undefined
            try await bind(pattern, to: source, in: kind == .varKind ? scope.functionScope() : scope)

        case let .importDecl(path, defaultName, namespace, named):
            let exports = await loadModule(path, from: scope)
            if let defaultName { scope.declare(defaultName, exports["default"] ?? .undefined) }
            if let namespace {
                let moduleObject = JSObject(className: "Module")
                for (key, value) in exports { try moduleObject.set(key, value) }
                scope.declare(namespace, .object(moduleObject))
            }
            for specifier in named { scope.declare(specifier.local, exports[specifier.imported] ?? .undefined) }

        case let .exportDecl(declaration, named, defaultValue):
            if let declaration {
                try await exec(declaration, scope)
                for name in Self.boundNames(of: declaration) { scope.recordExport(name, scope.lookup(name) ?? .undefined) }
            }
            for specifier in named { scope.recordExport(specifier.exported, scope.lookup(specifier.local) ?? .undefined) }
            if let defaultValue { scope.recordExport("default", try await eval(defaultValue, scope)) }
        }
    }

    /// The names a declaration binds (for recording `export`s).
    static func boundNames(of statement: Statement) -> [String] {
        switch statement {
        case let .variable(_, name, _, _): return [name]
        case let .functionDecl(decl): return [decl.name]
        case let .classDecl(decl): return [decl.name]
        case let .destructuring(_, pattern, _): return patternNames(pattern)
        default: return []
        }
    }

    private static func patternNames(_ pattern: BindingPattern) -> [String] {
        switch pattern {
        case let .identifier(name, _): return [name]
        case let .object(properties, rest): return properties.flatMap { patternNames($0.target) } + (rest.map { [$0] } ?? [])
        case let .array(elements, rest): return elements.compactMap { $0 }.flatMap { patternNames($0) } + (rest.map { patternNames($0) } ?? [])
        }
    }

    /// The `let`/`const` names declared in a C-style `for` initializer — the bindings
    /// that are copied fresh into each iteration's scope. `var` is excluded (it is
    /// function-scoped and shared across iterations).
    private static func perIterationBindingNames(_ initializer: [Statement]) -> [String] {
        var names: [String] = []
        for statement in initializer {
            switch statement {
            case let .variable(kind, name, _, _) where kind != .varKind: names.append(name)
            case let .destructuring(kind, pattern, _) where kind != .varKind: names.append(contentsOf: patternNames(pattern))
            default: break
            }
        }
        return names
    }

    /// A fresh loop-iteration scope carrying copies of the per-iteration bindings'
    /// current values, so each iteration's closures capture their own snapshot.
    private func copyIterationScope(_ names: [String], from source: Scope, parent: Scope) -> Scope {
        let fresh = Scope(parent: parent)
        for name in names { if let value = source.lookup(name) { fresh.declare(name, value) } }
        return fresh
    }

    /// Pre-declares every `var` name in `statements` as `undefined` in `scope` (a
    /// function or the global scope), so a `var` inside a block/`if`/loop is visible
    /// across the whole function — JS hoisting. Nested function and class bodies have
    /// their own function scope and are not descended into.
    func hoistVars(in statements: [Statement], into scope: Scope) {
        var names: [String] = []
        Self.collectVarNames(statements, into: &names)
        for name in names where !scope.hasLocal(name) { scope.declare(name, .undefined) }
    }

    private static func collectVarNames(_ statements: [Statement], into names: inout [String]) {
        for statement in statements { collectVarNames(statement, into: &names) }
    }

    private static func collectVarNames(_ statement: Statement, into names: inout [String]) {
        switch statement {
        case let .variable(kind, name, _, _):
            if kind == .varKind { names.append(name) }
        case let .destructuring(kind, pattern, _):
            if kind == .varKind { names.append(contentsOf: patternNames(pattern)) }
        case let .block(body):
            collectVarNames(body, into: &names)
        case let .ifStmt(_, thenBody, elseBody):
            collectVarNames(thenBody, into: &names)
            if let elseBody { collectVarNames(elseBody, into: &names) }
        case let .whileStmt(_, body):
            collectVarNames(body, into: &names)
        case let .doWhile(body, _):
            collectVarNames(body, into: &names)
        case let .forC(initializer, _, _, body):
            collectVarNames(initializer, into: &names); collectVarNames(body, into: &names)
        case let .forOf(declareKind, target, _, body), let .forIn(declareKind, target, _, body):
            if declareKind == .varKind { names.append(contentsOf: patternNames(target)) }
            collectVarNames(body, into: &names)
        case let .switchStmt(_, cases, defaultBody):
            for clause in cases { collectVarNames(clause.body, into: &names) }
            if let defaultBody { collectVarNames(defaultBody, into: &names) }
        case let .tryStmt(body, _, catchBody, finallyBody):
            collectVarNames(body, into: &names)
            if let catchBody { collectVarNames(catchBody, into: &names) }
            if let finallyBody { collectVarNames(finallyBody, into: &names) }
        case let .labeled(_, body):
            collectVarNames(body, into: &names)
        default:
            break // function/class declarations own their `var`s; expressions bind none
        }
    }

    /// Binds a destructuring pattern against a value, declaring leaf names in `scope`.
    func bind(_ pattern: BindingPattern, to value: JSValue, in scope: Scope) async throws {
        switch pattern {
        case let .identifier(name, defaultValue):
            var bound = value
            if bound.isNullish, let defaultValue { bound = try await eval(defaultValue, scope) }
            scope.declare(name, bound)

        case let .object(properties, rest):
            var taken: Set<String> = []
            for property in properties {
                taken.insert(property.key)
                let element = try await member(value, property.key)
                try await bind(property.target, to: element, in: scope)
            }
            if let rest {
                let remainder = JSObject()
                if case let .object(object) = value {
                    for key in object.ownKeys where !taken.contains(key) { try remainder.set(key, try object.get(key)) }
                }
                scope.declare(rest, .object(remainder))
            }

        case let .array(elements, rest):
            let items = (try? await iterate(value)) ?? []
            for (index, element) in elements.enumerated() {
                guard let element else { continue } // hole
                try await bind(element, to: index < items.count ? items[index] : .undefined, in: scope)
            }
            if let rest {
                let remainder = elements.count < items.count ? Array(items[elements.count...]) : []
                try await bind(rest, to: .array(JSArray(remainder)), in: scope)
            }
        }
    }

    /// Binds a for-of/for-in loop target — an identifier or a destructuring pattern
    /// (`for (const [k, v] of map)`). A declaration binds into the iteration scope;
    /// without one, a bare identifier assigns the nearest existing binding.
    private func bindLoopTarget(_ target: BindingPattern, _ value: JSValue, _ declareKind: VarKind?,
                                _ iterationScope: Scope, _ outerScope: Scope) async throws {
        if declareKind == .varKind {
            // `for (var x of …)` — x is function-scoped and survives the loop.
            try await bind(target, to: value, in: iterationScope.functionScope())
        } else if declareKind != nil {
            try await bind(target, to: value, in: iterationScope)
        } else if case let .identifier(name, _) = target {
            if !outerScope.assignExisting(name, value) { outerScope.root.declare(name, value) }
        } else {
            try await bind(target, to: value, in: iterationScope)
        }
    }

    private func execSwitch(_ subject: Expression, _ cases: [SwitchCase],
                            _ defaultBody: [Statement]?, _ scope: Scope) async throws {
        let value = try await eval(subject, scope)
        let switchScope = Scope(parent: scope)
        do {
            var start: Int?
            for (index, clause) in cases.enumerated() where start == nil {
                if strictEquals(value, try await eval(clause.test, switchScope)) { start = index }
            }
            if let start {
                for index in start..<cases.count { try await execStatements(cases[index].body, switchScope) }
            } else if let defaultBody {
                try await execStatements(defaultBody, switchScope)
            }
        } catch let s as BreakSignal where s.label == nil {}
        // A labeled `break` propagates past the switch to its labeled statement.
    }

    private func execTry(_ body: [Statement], _ catchName: String?, _ catchBody: [Statement]?,
                         _ finallyBody: [Statement]?, _ scope: Scope) async throws {
        func runFinally() async throws {
            if let finallyBody { try await execStatements(finallyBody, Scope(parent: scope)) }
        }
        do {
            do {
                try await execStatements(body, Scope(parent: scope))
            } catch let thrown as JSThrow {
                guard let catchBody else { throw thrown }
                let catchScope = Scope(parent: scope)
                if let catchName { catchScope.declare(catchName, thrown.value) }
                try await execStatements(catchBody, catchScope)
            }
        } catch {
            // A non-JSThrow signal (return/break/continue/limit) or a rethrow:
            // finally still runs, then the signal propagates.
            try await runFinally()
            throw error
        }
        try await runFinally()
    }

    // MARK: Expressions

    func eval(_ expression: Expression, _ scope: Scope) async throws -> JSValue {
        switch expression {
        case let .number(value): return .number(value)
        case let .string(value): return .string(value)
        case let .boolean(value): return .boolean(value)
        case .nullLiteral: return .null
        case .undefinedLiteral: return .undefined
        case .thisExpr: return scope.currentThis()
        case let .regex(pattern, flags): return try makeRegex(pattern, flags)

        case let .identifier(name):
            if let value = scope.lookup(name) { return value }
            // Fall back to a property of the global object: UMD bundles do
            // `global.Name = factory()` (global === globalThis/window) and later code
            // reads bare `Name`, which in a browser resolves to `window.Name`.
            if globalObject.hasOwn(name) { return (try? globalObject.get(name)) ?? .undefined }
            return .undefined

        case let .templateLiteral(quasis, expressions):
            var result = ""
            for (offset, quasi) in quasis.enumerated() {
                result += quasi
                if offset < expressions.count { result += try await eval(expressions[offset], scope).toJSString }
            }
            return .string(result)

        case let .taggedTemplate(tag, quasis, expressions):
            // `tag`…${x}…`` → tag(cookedStrings, ...values). (No `.raw`; JSArray
            // carries no props — enough for html/htm/css-style tags.)
            let strings = JSArray(quasis.map { .string($0) })
            var callArgs: [JSValue] = [.array(strings)]
            for expression in expressions { callArgs.append(try await eval(expression, scope)) }
            let function = try await eval(tag, scope)
            return try await callValue(function, callArgs, this: .undefined, describeCallee: "tagged template")

        case let .array(elements):
            var out: [JSValue] = []
            for element in elements {
                if case let .spread(inner) = element {
                    out.append(contentsOf: try await iterate(eval(inner, scope)))
                } else {
                    out.append(try await eval(element, scope))
                }
            }
            return .array(JSArray(out))

        case let .object(entries):
            let object = JSObject()
            for entry in entries {
                if case let .spread(inner) = entry.value {
                    if case let .object(source) = try await eval(inner, scope) {
                        for key in source.ownKeys { try object.set(key, try source.get(key)) }
                    }
                    continue
                }
                let key: String
                if let computed = entry.computedKey { key = try await eval(computed, scope).toJSString }
                else { key = entry.key }
                switch entry.kind {
                case .getter:
                    if let fn = methodFunction(entry.value, name: key, scope) { object.accessors[key, default: JSAccessor()].getter = fn }
                case .setter:
                    if let fn = methodFunction(entry.value, name: key, scope) { object.accessors[key, default: JSAccessor()].setter = fn }
                case .method:
                    // A method shorthand binds `this` to the receiver (not lexical).
                    if let fn = methodFunction(entry.value, name: key, scope) { try object.set(key, .function(fn)) }
                    else { try object.set(key, try await eval(entry.value, scope)) }
                case .normal:
                    try object.set(key, try await eval(entry.value, scope))
                }
            }
            return .object(object)

        case .spread:
            throw JSThrow(value: JSInterpreter.jsError("SyntaxError: unexpected spread"))

        case let .yieldExpr(argument, delegate):
            // Eager generator: append to the current invocation's collector. The
            // parser only emits this inside a generator body, so a sink is present;
            // guard anyway rather than crash.
            guard !yieldSinks.isEmpty else {
                throw JSThrow(value: JSInterpreter.jsError("SyntaxError: yield outside a generator"))
            }
            let value = argument == nil ? .undefined : try await eval(argument!, scope)
            if delegate {
                for element in try await iterate(value) { yieldSinks[yieldSinks.count - 1].append(element) }
            } else {
                yieldSinks[yieldSinks.count - 1].append(value)
            }
            return .undefined // eager model can't receive a value back from .next(v)

        case let .member(object, property):
            let base = try await eval(object, scope)
            return try await member(base, property)

        case let .index(object, index):
            let base = try await eval(object, scope)
            let key = try await eval(index, scope)
            return try await indexGet(base, key)

        case let .unary(op, operand):
            return try await applyUnary(op, operand, scope)

        case let .binary(op, left, right):
            return try await applyBinary(op, left, right, scope)

        case let .ternary(condition, thenValue, elseValue):
            return try await eval(condition, scope).toBoolean
                ? try await eval(thenValue, scope) : try await eval(elseValue, scope)

        case let .assign(op, target, value):
            return try await evalAssign(op, target, value, scope)

        case let .update(op, prefix, target):
            return try await evalUpdate(op, prefix, target, scope)

        case let .arrow(parameters, body, isAsync, isArrow):
            // `=>` gets lexical `this` (isArrow); a `function(){}` expression gets
            // dynamic `this`, bound by the call — so o.foo() sees o as `this`.
            return .function(makeFunction(name: "", parameters: parameters,
                                          body: body, defScope: scope, isArrow: isArrow, isAsync: isAsync))

        case let .call(callee, arguments):
            return try await evalCall(callee, arguments, scope)

        case let .newExpr(callee, arguments):
            return try await evalNew(.identifier(callee), arguments, scope)

        case let .newExprDynamic(callee, arguments):
            return try await evalNew(callee, arguments, scope)

        case let .sequence(expressions):
            var last: JSValue = .undefined
            for expression in expressions { last = try await eval(expression, scope) }
            return last

        case .superExpr:
            // Bare `super` yields the base prototype so `super.prop` reads resolve;
            // `super(...)` / `super.m(...)` calls are handled in evalCall.
            return scope.lookupSuperPrototype().map { .object($0) } ?? .undefined

        case let .awaitExpr(inner):
            return try await resolveAwaited(eval(inner, scope))

        case let .optionalLink(inner):
            let value = try await eval(inner, scope)
            if value.isNullish { throw OptionalShortCircuit() }
            return value

        case let .optionalChain(inner):
            do { return try await eval(inner, scope) } catch is OptionalShortCircuit { return .undefined }
        }
    }

    // MARK: Assignment / update

    private enum LValue {
        case binding(String)
        case member(JSValue, String)
        case index(JSValue, JSValue)
    }

    private func resolveLValue(_ expression: Expression, _ scope: Scope) async throws -> LValue {
        switch expression {
        case let .identifier(name): return .binding(name)
        case let .member(object, property): return .member(try await eval(object, scope), property)
        case let .index(object, index): return .index(try await eval(object, scope), try await eval(index, scope))
        default: throw JSThrow(value: JSInterpreter.jsError("SyntaxError: invalid assignment target"))
        }
    }

    private func readLValue(_ lvalue: LValue, _ scope: Scope) async throws -> JSValue {
        switch lvalue {
        case let .binding(name): return scope.lookup(name) ?? .undefined
        case let .member(object, property): return try await member(object, property)
        case let .index(object, key): return try await indexGet(object, key)
        }
    }

    private func writeLValue(_ lvalue: LValue, _ value: JSValue, _ scope: Scope) async throws {
        switch lvalue {
        case let .binding(name):
            if !scope.assignExisting(name, value) { scope.root.declare(name, value) }
        case let .member(object, property):
            try await memberSet(object, property, value)
        case let .index(object, key):
            try await indexSet(object, key, value)
        }
    }

    private func evalAssign(_ op: String, _ target: Expression, _ value: Expression, _ scope: Scope) async throws -> JSValue {
        // Destructuring assignment: `[a, b] = xs`, `({ x, y } = obj)`. The parser
        // gives an array/object-literal target; assign each piece to its lvalue.
        if op == "=" {
            switch target {
            case .array, .object:
                let rhs = try await eval(value, scope)
                try await destructureAssign(target, rhs, scope)
                return rhs
            default:
                break
            }
        }
        let lvalue = try await resolveLValue(target, scope)
        // Logical assignment short-circuits: only evaluate/assign the RHS when needed.
        if op == "&&=" || op == "||=" || op == "??=" {
            let current = try await readLValue(lvalue, scope)
            let shouldAssign: Bool
            switch op {
            case "&&=": shouldAssign = current.toBoolean
            case "||=": shouldAssign = !current.toBoolean
            default: shouldAssign = current.isNullish
            }
            guard shouldAssign else { return current }
            let rhs = try await eval(value, scope)
            try await writeLValue(lvalue, rhs, scope)
            return rhs
        }
        let rhs = try await eval(value, scope)
        let result: JSValue
        if op == "=" {
            result = rhs
        } else {
            let current = try await readLValue(lvalue, scope)
            result = try applyBinaryValues(String(op.dropLast()), current, rhs)
        }
        try await writeLValue(lvalue, result, scope)
        return result
    }

    /// Assigns `value` into a destructuring-assignment target — array/object
    /// literals whose leaves are existing lvalues (identifiers, members, indices),
    /// with `...rest` and `= default` (applied when the piece is `undefined`).
    private func destructureAssign(_ target: Expression, _ value: JSValue, _ scope: Scope) async throws {
        // `piece = default` inside a pattern: default applies only when undefined.
        if case let .assign("=", inner, defaultExpression) = target {
            var resolved = value
            if case .undefined = value { resolved = try await eval(defaultExpression, scope) }
            try await destructureAssign(inner, resolved, scope)
            return
        }
        switch target {
        case let .array(elements):
            let items = (try? await iterate(value)) ?? []
            for (index, element) in elements.enumerated() {
                if case let .spread(inner) = element {
                    try await destructureAssign(inner, .array(JSArray(index < items.count ? Array(items[index...]) : [])), scope)
                } else {
                    try await destructureAssign(element, index < items.count ? items[index] : .undefined, scope)
                }
            }
        case let .object(entries):
            var taken: Set<String> = []
            for entry in entries {
                if entry.key == ObjectEntry.spreadKey {
                    guard case let .spread(inner) = entry.value else { continue }
                    let remainder = JSObject()
                    if case let .object(object) = value {
                        for key in object.ownKeys where !taken.contains(key) { try remainder.set(key, try object.get(key)) }
                    }
                    try await destructureAssign(inner, .object(remainder), scope)
                    continue
                }
                let key = entry.computedKey != nil ? try await eval(entry.computedKey!, scope).toJSString : entry.key
                taken.insert(key)
                try await destructureAssign(entry.value, try await member(value, key), scope)
            }
        default:
            let lvalue = try await resolveLValue(target, scope)
            try await writeLValue(lvalue, value, scope)
        }
    }

    private func evalUpdate(_ op: String, _ prefix: Bool, _ target: Expression, _ scope: Scope) async throws -> JSValue {
        let lvalue = try await resolveLValue(target, scope)
        let old = try await readLValue(lvalue, scope).toNumber
        let new = op == "++" ? old + 1 : old - 1
        try await writeLValue(lvalue, .number(new), scope)
        return .number(prefix ? new : old)
    }

    // MARK: Calls / new

    /// Expands any `...spread` arguments into a flat argument list.
    private func evalArguments(_ arguments: [Expression], _ scope: Scope) async throws -> [JSValue] {
        var values: [JSValue] = []
        for argument in arguments {
            if case let .spread(inner) = argument {
                values.append(contentsOf: try await iterate(eval(inner, scope)))
            } else {
                values.append(try await eval(argument, scope))
            }
        }
        return values
    }

    private func evalCall(_ callee: Expression, _ arguments: [Expression], _ scope: Scope) async throws -> JSValue {
        // super(...) — call the base constructor with the current instance as this.
        if case .superExpr = callee {
            let args = try await evalArguments(arguments, scope)
            if let superConstructor = scope.lookupSuperConstructor() {
                let result = try await superConstructor.call(args, scope.currentThis())
                // A builtin base (e.g. Error) returns a fresh object rather than
                // mutating `this`; copy its props over so `class X extends Error {
                // constructor(m){ super(m) } }` actually sets this.message/name. Copy
                // from `properties` directly (Error's message/stack are non-enumerable,
                // so they aren't in ownKeys) and keep them non-enumerable on `this`.
                if case let .object(base) = result, case let .object(instance) = scope.currentThis() {
                    for (key, value) in base.properties where instance.properties[key] == nil {
                        instance.properties[key] = value
                    }
                }
            }
            return .undefined
        }
        // super.method(...) — resolve on the base prototype, this = current instance.
        if case let .member(object, property) = callee, case .superExpr = object {
            let method = try scope.lookupSuperPrototype()?.get(property) ?? .undefined
            let args = try await evalArguments(arguments, scope)
            return try await callValue(method, args, this: scope.currentThis(), describeCallee: "super.\(property)")
        }
        // Method call: keep the receiver so `this` is bound to it.
        if case let .member(object, property) = callee {
            let receiver = try await eval(object, scope)
            let function = try await member(receiver, property)
            let args = try await evalArguments(arguments, scope)
            return try await callValue(function, args, this: receiver,
                                       describeCallee: "\(describe(receiver)).\(property)")
        }
        // `a?.b()` optional call.
        if case let .optionalChain(inner) = callee {
            do { return try await evalCall(inner, arguments, scope) }
            catch is OptionalShortCircuit { return .undefined }
        }
        if case let .optionalLink(inner) = callee {
            let receiverExpr = inner
            // The link short-circuits to undefined when its base is nullish.
            let receiver = try await eval(receiverExpr, scope)
            if receiver.isNullish { throw OptionalShortCircuit() }
            let args = try await evalArguments(arguments, scope)
            return try await callValue(receiver, args, this: .undefined, describeCallee: "call")
        }
        let function = try await eval(callee, scope)
        let args = try await evalArguments(arguments, scope)
        return try await callValue(function, args, this: .undefined, describeCallee: calleeName(callee))
    }

    func callValue(_ function: JSValue, _ arguments: [JSValue], this: JSValue,
                   describeCallee: @autoclosure () -> String) async throws -> JSValue {
        // `describeCallee` is only for the error below, so it is an autoclosure: a
        // method call must not eagerly `describe(receiver)` (which serializes the whole
        // receiver — O(n) for a large array, so `a.push(x)` in a loop became O(n²)).
        guard case let .function(fn) = function else {
            throw JSThrow(value: JSInterpreter.jsError("TypeError: \(describeCallee()) is not a function"))
        }
        return try await fn.call(arguments, this)
    }

    private func evalNew(_ callee: Expression, _ arguments: [Expression], _ scope: Scope) async throws -> JSValue {
        let args = try await evalArguments(arguments, scope)
        // Built-in constructors by bare name (Error/Date/RegExp/Map/…). These produce
        // exotic/primitive values (`.date`, `.regex`, host objects) that the generic
        // user-class `construct()` can't represent, so route them here unless the name
        // is bound to a genuine user constructor (a real class shadows the builtin).
        if case let .identifier(name) = callee {
            let bound = scope.lookup(name)
            let isUserConstructor: Bool = {
                guard case let .function(fn)? = bound else { return false }
                if fn.isConstructor { return true }
                // A built-in constructor whose `.prototype` is a generic method
                // holder (Object/Array/String/…) is not a user class: `new Array(5)`
                // must still route to constructBuiltin, not the generic construct().
                if case let .object(prototype)? = fn.properties["prototype"], prototype.host is GenericPrototype {
                    return false
                }
                return fn.properties["prototype"] != nil
            }()
            if !isUserConstructor, let builtin = try constructBuiltin(name, args) { return builtin }
        }
        let constructor = try await eval(callee, scope)
        guard case let .function(fn) = constructor else {
            // A bare-identifier builtin that also isn't a scope function.
            if case let .identifier(name) = callee, let builtin = try constructBuiltin(name, args) { return builtin }
            throw JSThrow(value: JSInterpreter.jsError("TypeError: \(calleeName(callee)) is not a constructor"))
        }
        return try await construct(fn, args)
    }

    /// `new fn(args)`: make an instance whose prototype is `fn.prototype`, run the
    /// constructor with `this` bound to it, and keep the instance unless the
    /// constructor returns its own object.
    func construct(_ fn: JSFunction, _ arguments: [JSValue]) async throws -> JSValue {
        let prototype: JSObject?
        if case let .object(proto)? = fn.properties["prototype"] { prototype = proto } else { prototype = nil }
        let instance = JSObject(className: fn.name.isEmpty ? "Object" : fn.name, prototype: prototype)
        let result = try await fn.call(arguments, .object(instance))
        // A constructor that returns an object — a function is one — yields that
        // value instead of `this` (so `new Function(…)` returns the built function).
        switch result {
        case .object, .function: return result
        default: return .object(instance)
        }
    }

    // MARK: Functions / classes

    func makeFunction(name: String, parameters: [Parameter], body: ArrowBody,
                      defScope: Scope, isArrow: Bool, isAsync: Bool = false,
                      isGenerator: Bool = false) -> JSFunction {
        let function = JSFunction(name: name) { [weak self] arguments, thisValue in
            guard let self else { return .undefined }
            func invoke() async throws -> JSValue {
                self.callDepth += 1
                defer { self.callDepth -= 1 }
                if self.callDepth > self.limits.maxCallDepth {
                    throw EvaluationLimitExceeded(reason: "call depth (\(self.limits.maxCallDepth))")
                }
                let scope = Scope(parent: defScope)
                scope.isFunctionScope = true // this function's `var`s hoist here
                // Sloppy-mode `this`: a non-arrow function called with no receiver
                // (or null/undefined via call/apply) sees the global object, not
                // undefined. This is the classic globalThis idiom `(function(){ return
                // this })()` / `Function("return this")()`, pervasive in UMD/polyfills.
                if !isArrow { scope.thisBinding = thisValue.isNullish ? .object(self.globalObject) : thisValue }
                try await self.bindParameters(parameters, arguments, into: scope)
                if !isArrow { scope.declare("arguments", .array(JSArray(arguments))) }
                if case let .block(statements) = body { self.hoistVars(in: statements, into: scope) }
                // A generator runs its body eagerly, collecting every yield, and
                // returns them as an array (works with spread / for-of / Array.from).
                if isGenerator {
                    self.yieldSinks.append([])
                    do {
                        if case let .block(statements) = body { try await self.execStatements(statements, scope) }
                    } catch is ReturnSignal {
                        // a generator's `return` ends iteration; its value isn't yielded
                    } catch var thrown as JSThrow {
                        _ = self.yieldSinks.popLast() // don't leak the sink on a throw
                        thrown.stack.append(name.isEmpty ? "<anonymous>" : name)
                        throw thrown
                    } catch {
                        _ = self.yieldSinks.popLast()
                        throw error
                    }
                    return .array(JSArray(self.yieldSinks.popLast() ?? []))
                }
                do {
                    switch body {
                    case let .expression(expression):
                        return try await self.eval(expression, scope)
                    case let .block(statements):
                        try await self.execStatements(statements, scope)
                    }
                } catch let signal as ReturnSignal {
                    return signal.value
                } catch var thrown as JSThrow {
                    thrown.stack.append(name.isEmpty ? "<anonymous>" : name) // record the unwind path
                    throw thrown
                }
                return .undefined
            }
            // An async function always returns a Promise (rejected if the body threw),
            // so `f().then(…)` works, not just `await f()`. A generator returns its
            // array directly (async generators aren't modeled).
            if isAsync, !isGenerator {
                do { return self.settledPromise(state: "fulfilled", value: try await invoke()) }
                catch let thrown as JSThrow { return self.settledPromise(state: "rejected", value: thrown.value) }
            }
            return try await invoke()
        }
        // Every non-arrow function has a default `.prototype` object, so
        // `Fn.prototype.method = …` (then `new Fn()`) works without reassigning it.
        // (No `constructor` back-ref, to avoid a reference cycle.)
        if !isArrow { function.properties["prototype"] = .object(JSObject(className: "\(name).prototype")) }
        return function
    }

    /// Binds call arguments to parameters: applies `= default` (only for a missing
    /// or `undefined` argument, as in JS) and collects a `...rest` into an array.
    func bindParameters(_ parameters: [Parameter], _ arguments: [JSValue], into scope: Scope) async throws {
        for (index, parameter) in parameters.enumerated() {
            if parameter.isRest {
                let rest = index < arguments.count ? Array(arguments[index...]) : []
                scope.declare(parameter.name, .array(JSArray(rest)))
                break
            }
            var value = index < arguments.count ? arguments[index] : .undefined
            if case .undefined = value, let defaultValue = parameter.defaultValue {
                value = try await eval(defaultValue, scope)
            }
            if let pattern = parameter.pattern {
                try await bind(pattern, to: value, in: scope)
            } else {
                scope.declare(parameter.name, value)
            }
        }
    }

    /// Builds a method (dynamic `this`, not lexical) from a method/accessor value —
    /// the parser stores the body as an arrow node, but a method rebinds `this`.
    private func methodFunction(_ expression: Expression, name: String, _ scope: Scope) -> JSFunction? {
        guard case let .arrow(parameters, body, isAsync, _) = expression else { return nil }
        return makeFunction(name: name, parameters: parameters, body: body, defScope: scope, isArrow: false, isAsync: isAsync)
    }


    private func makeClass(_ declaration: ClassDecl, _ defScope: Scope) async throws -> JSFunction {
        // A scope carrying `super` for the class's methods and constructor.
        let classScope = Scope(parent: defScope)
        var superConstructor: JSFunction?
        var superPrototype: JSObject?
        if let superName = declaration.superName, case let .function(base) = scope(defScope, superName) {
            superConstructor = base
            if case let .object(proto)? = base.properties["prototype"] { superPrototype = proto }
        }
        classScope.superConstructor = superConstructor
        classScope.superPrototype = superPrototype

        let prototype = JSObject(className: "\(declaration.name).prototype", prototype: superPrototype)
        var constructorBody: [Statement]?
        var constructorParameters: [Parameter] = []
        var instanceFields: [(String, Expression?)] = []
        var statics: [(String, JSValue)] = []
        var staticFields: [(String, Expression?)] = []

        for member in declaration.members {
            switch member {
            case let .method(name, isStatic, isAsync, kind, parameters, body, computedKey):
                let name = computedKey != nil ? try await eval(computedKey!, classScope).toJSString : name
                if name == "constructor" {
                    constructorParameters = parameters
                    constructorBody = body
                    continue
                }
                let function = makeFunction(name: name, parameters: parameters,
                                            body: .block(body), defScope: classScope, isArrow: false, isAsync: isAsync)
                switch kind {
                case .getter: if !isStatic { prototype.accessors[name, default: JSAccessor()].getter = function }
                case .setter: if !isStatic { prototype.accessors[name, default: JSAccessor()].setter = function }
                case .normal, .method:
                    if isStatic { statics.append((name, .function(function))) }
                    else { try prototype.set(name, .function(function)) }
                }
            case let .field(name, isStatic, value, computedKey):
                let name = computedKey != nil ? try await eval(computedKey!, classScope).toJSString : name
                if isStatic { staticFields.append((name, value)) } else { instanceFields.append((name, value)) }
            }
        }

        let constructor = JSFunction(name: declaration.name, isConstructor: true) { [weak self] arguments, thisValue in
            guard let self else { return .undefined }
            // Instance fields initialize before the constructor body runs.
            if case let .object(instance) = thisValue {
                let fieldScope = Scope(parent: classScope)
                fieldScope.thisBinding = thisValue
                for (name, value) in instanceFields {
                    let fieldValue = value != nil ? try await self.eval(value!, fieldScope) : .undefined
                    try instance.set(name, fieldValue)
                }
            }
            let scope = Scope(parent: classScope)
            scope.thisBinding = thisValue
            try await self.bindParameters(constructorParameters, arguments, into: scope)
            if let constructorBody {
                do { try await self.execStatements(constructorBody, scope) }
                catch let signal as ReturnSignal { return signal.value }
            } else if let superConstructor {
                // Implicit constructor with a base: forward the arguments to super,
                // then merge any builtin-base state (Error's message/name) onto this.
                let result = try await superConstructor.call(arguments, thisValue)
                if case let .object(base) = result, case let .object(instance) = thisValue {
                    for (key, value) in base.properties where instance.properties[key] == nil {
                        instance.properties[key] = value
                    }
                }
            }
            return .undefined
        }
        constructor.properties["prototype"] = .object(prototype)
        try prototype.set("constructor", .function(constructor))
        for (name, value) in statics { constructor.properties[name] = value }
        for (name, value) in staticFields {
            constructor.properties[name] = value != nil ? try await eval(value!, classScope) : .undefined
        }
        return constructor
    }

    private func scope(_ scope: Scope, _ name: String) -> JSValue { scope.lookup(name) ?? .undefined }

    // MARK: Iteration helpers

    /// The synchronously-iterable cases (array, string, Map/Set, classList). Returns
    /// nil for anything else — notably a custom `Symbol.iterator`, which needs async.
    func iterateSimple(_ value: JSValue) -> [JSValue]? {
        switch value {
        case let .array(array): return array.elements
        case let .string(string): return string.map { .string(String($0)) }
        case let .object(object):
            if let store = object.host as? MapStore {
                if object.className == "Set" { return store.entries.map { $0.value } }
                return store.entries.map { .array(JSArray([$0.key, $0.value])) }
            }
            if object.className == "DOMTokenList", case let .array(tokens)? = object.properties["__tokens"] {
                return tokens.elements
            }
            return nil
        default:
            return nil
        }
    }

    func iterate(_ value: JSValue) async throws -> [JSValue] {
        if let simple = iterateSimple(value) { return simple }
        // A custom `[Symbol.iterator]()` protocol: call it, then drain next().
        if case let .object(object) = value,
           case let .function(iteratorFactory) = (try? object.get("Symbol(Symbol.iterator)")) ?? .undefined {
            return try await drainIterator(iteratorFactory.call([], value))
        }
        throw JSThrow(value: JSInterpreter.jsError("TypeError: \(describe(value)) is not iterable"))
    }

    /// Drains an iterator object (`{ next() { … } }`) until `done`, bounded so an
    /// infinite iterator fails loud on the step budget instead of hanging.
    private func drainIterator(_ iterator: JSValue) async throws -> [JSValue] {
        guard case let .object(iteratorObject) = iterator,
              case let .function(nextFn)? = try? iteratorObject.get("next") else { return [] }
        var out: [JSValue] = []
        while true {
            try tick() // respects the step budget; an endless iterator stops here
            guard out.count < Self.maxAllocation else {
                throw EvaluationLimitExceeded(reason: "iterator length (\(Self.maxAllocation))")
            }
            let step = try await nextFn.call([], iterator)
            guard case let .object(result) = step else { break }
            if (try? result.get("done"))?.toBoolean == true { break }
            out.append((try? result.get("value")) ?? .undefined)
        }
        return out
    }

    private func enumerationKeys(_ value: JSValue) throws -> [String] {
        switch value {
        case let .object(object): return object.ownKeys
        case let .array(array): return array.elements.indices.map(String.init)
        case let .string(string): return (0..<string.count).map(String.init)
        default: return []
        }
    }

    // MARK: await / promises (minimal; the event loop lives in the DOM tier)

    /// Resolves an awaited value. A settled Promise yields its value; anything
    /// else passes through (so `await 5` is 5). Pending promises are driven by
    /// draining the microtask queue up to the loop budget.
    func resolveAwaited(_ value: JSValue) async throws -> JSValue {
        guard case let .object(object) = value, object.className == "Promise" else { return value }
        var turns = 0
        while case let .string(state)? = object.properties["__state"], state == "pending" {
            guard !microtasks.isEmpty, turns < limits.maxEventLoopTurns else { break }
            let task = microtasks.removeFirst()
            try await task()
            turns += 1
        }
        // Awaiting observes the outcome, so the rejection is no longer unhandled.
        unhandledRejections[ObjectIdentifier(object)] = nil
        if case let .string(state)? = object.properties["__state"], state == "rejected" {
            throw JSThrow(value: object.properties["__value"] ?? .undefined)
        }
        return object.properties["__value"] ?? .undefined
    }

    // MARK: Diagnostics helpers

    /// An uncaught throw's message plus the function frames it unwound through
    /// (innermost first) — the breadcrumb for locating a failure in a minified bundle.
    func describeThrow(_ thrown: JSThrow) -> String {
        let base = describe(thrown.value)
        guard !thrown.stack.isEmpty else { return base }
        return "\(base) [in \(thrown.stack.prefix(12).joined(separator: " ← "))]"
    }

    func describe(_ value: JSValue) -> String {
        switch value {
        case let .string(string): return "\"\(string.prefix(80))\""
        case let .object(object):
            // Surface an Error's real message rather than "[object Object]".
            if case let .string(message)? = object.properties["message"] {
                let name = { if case let .string(n)? = object.properties["name"] { return n }; return "Error" }()
                return "\(name): \(message)"
            }
            return value.toJSString
        default: return value.toJSString
        }
    }

    private func calleeName(_ expression: Expression) -> String {
        if case let .identifier(name) = expression { return name }
        if case let .member(_, property) = expression { return property }
        return "value"
    }

    // MARK: Embedding convenience

    /// Parses and runs a script's statements in the global scope. Parse errors
    /// throw; runtime throws and unsupported constructs become diagnostics.
    func run(source: String) async throws {
        await runScript(try Parser.parseStatements(source))
    }

    /// A global binding after a run (for tests and simple embedding).
    func lookup(_ name: String) -> JSValue { globalScope.lookup(name) ?? .undefined }

    func makeRegex(_ pattern: String, _ flags: String) throws -> JSValue {
        var options: NSRegularExpression.Options = []
        if flags.contains("i") { options.insert(.caseInsensitive) }
        if flags.contains("m") { options.insert(.anchorsMatchLines) }
        if flags.contains("s") { options.insert(.dotMatchesLineSeparators) }
        let translated = Self.translateJSRegexToICU(pattern)
        do { return .regex(try NSRegularExpression(pattern: translated, options: options), flags: flags) }
        catch { throw JSThrow(value: JSInterpreter.jsError("SyntaxError: invalid regular expression /\(pattern)/\(flags)")) }
    }

    /// Bridges the few JS-vs-ICU regex differences NSRegularExpression trips on. Most
    /// syntax is shared; the common divergence is inside a character class, where JS
    /// treats a bare `[` (and `&`) as literal but ICU reads `[` as a nested class and
    /// `&&` as set intersection. Escape those so a JS class means the same to ICU.
    /// (lodash's `[^[\]]` and similar path/tag regexes need this.)
    static func translateJSRegexToICU(_ pattern: String) -> String {
        var out = ""
        out.reserveCapacity(pattern.count + 8)
        let chars = Array(pattern)
        var inClass = false
        var index = 0
        while index < chars.count {
            let c = chars[index]
            if c == "\\" { // keep an escape and its escapee verbatim
                out.append(c)
                if index + 1 < chars.count { out.append(chars[index + 1]); index += 2 } else { index += 1 }
                continue
            }
            if !inClass {
                if c == "[" { inClass = true; out.append(c) }
                else if c == "{" {
                    // A `{` that isn't a valid quantifier (`{n}`, `{n,}`, `{n,m}`) is a
                    // literal in JS but a syntax error in ICU — escape it.
                    if let length = Self.quantifierLength(chars, index) {
                        out.append(contentsOf: chars[index ..< index + length]); index += length; continue
                    }
                    out.append("\\{")
                } else if c == "}" {
                    out.append("\\}") // any `}` not consumed by a quantifier above is literal
                } else {
                    out.append(c)
                }
            } else {
                if c == "]" { inClass = false; out.append(c) }
                else if c == "[" { out.append("\\[") } // literal in JS, nested-class start in ICU
                else if c == "&", index + 1 < chars.count, chars[index + 1] == "&" { out.append("\\&\\&"); index += 2; continue } // ICU set intersection
                else { out.append(c) }
            }
            index += 1
        }
        return out
    }

    /// If a valid quantifier (`{n}`, `{n,}`, `{n,m}`) starts at `start`, its length in
    /// characters; otherwise nil (the `{` is a literal). Keeps real quantifiers verbatim
    /// while escaping literal braces for ICU.
    private static func quantifierLength(_ chars: [Character], _ start: Int) -> Int? {
        var i = start + 1 // past `{`
        let digitsStart = i
        while i < chars.count, chars[i].isNumber { i += 1 }
        guard i > digitsStart else { return nil } // need at least one digit
        if i < chars.count, chars[i] == "," {
            i += 1
            while i < chars.count, chars[i].isNumber { i += 1 } // optional upper bound
        }
        guard i < chars.count, chars[i] == "}" else { return nil }
        return i - start + 1
    }
}
