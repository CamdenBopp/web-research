// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
/// The parsed source tree for the supported JS/TS subset. Kept separate from the
/// Swift-facing model: this is source syntax, not the lowered output.
public struct Program: Equatable {
    public var declarations: [Declaration]
}

public enum Declaration: Equatable {
    case function(FunctionDecl)
    case interfaceDecl(InterfaceDecl)
    case typeAlias(TypeAliasDecl)
}

public struct InterfaceDecl: Equatable {
    public var isExported: Bool
    public var name: String
    public var members: [InterfaceMember]
    public var doc: String?
}

public enum InterfaceMember: Equatable {
    case property(name: String, type: TypeRef?, optional: Bool, doc: String?)
    case method(name: String, parameters: [Parameter], returnType: TypeRef?, doc: String?)
}

public struct TypeAliasDecl: Equatable {
    public var isExported: Bool
    public var name: String
    public var union: [UnionMember]
    public var doc: String?
}

public enum UnionMember: Equatable {
    case stringLiteral(String)
    case type(TypeRef)
}

public struct FunctionDecl: Equatable {
    public var isExported: Bool
    public var isAsync: Bool
    public var name: String
    public var parameters: [Parameter]
    public var returnType: TypeRef?
    public var body: [Statement]
    public var doc: String?
    /// `function* name() {}` — a generator. The browser tier runs it eagerly
    /// (collects its yields); n8n and the transpiler fail loud on it.
    public var isGenerator: Bool = false
}

public struct Parameter: Equatable {
    public var name: String
    public var type: TypeRef?
    public var optional: Bool
    /// `= expr` default, applied when the argument is missing/undefined.
    public var defaultValue: Expression? = nil
    /// `...name` rest parameter, collecting the remaining arguments into an array.
    public var isRest: Bool = false
    /// A destructuring parameter (`({ a, b }) => …`); when set, `name` is empty.
    public var pattern: BindingPattern? = nil

    public init(name: String, type: TypeRef? = nil, optional: Bool = false,
                defaultValue: Expression? = nil, isRest: Bool = false, pattern: BindingPattern? = nil) {
        self.name = name
        self.type = type
        self.optional = optional
        self.defaultValue = defaultValue
        self.isRest = isRest
        self.pattern = pattern
    }
}

public indirect enum TypeRef: Equatable {
    case named(String)
    case array(TypeRef)
    case generic(String, [TypeRef])
}

public indirect enum Statement: Equatable {
    case returnStmt(Expression?)
    case expression(Expression)
    case variable(kind: VarKind, name: String, type: TypeRef?, value: Expression?)
    case ifStmt(condition: Expression, then: [Statement], elseBody: [Statement]?)
    case throwStmt(Expression)
    // Added for the browser rendering tier. Kept out of the transpiler's typed
    // lowering (it degrades or diagnoses them); the browser interpreter runs them.
    /// A bare `{ … }` block with its own scope.
    case block([Statement])
    case whileStmt(condition: Expression, body: [Statement])
    case doWhile(body: [Statement], condition: Expression)
    /// C-style `for (init; condition; update) body`. Any of the three heads may
    /// be absent; `initializer` holds zero or more declarators / an expression
    /// statement (`for (let i = 0, n = len; …)` yields two).
    case forC(initializer: [Statement], condition: Expression?, update: Expression?, body: [Statement])
    /// `for (declareKind target of iterable)` — the target is a name or a
    /// destructuring pattern (`for (const [k, v] of map)`); nil `declareKind`
    /// assigns an existing binding.
    case forOf(declareKind: VarKind?, target: BindingPattern, iterable: Expression, body: [Statement])
    /// `for (declareKind target in object)` — iterates the object's own keys.
    case forIn(declareKind: VarKind?, target: BindingPattern, object: Expression, body: [Statement])
    case switchStmt(subject: Expression, cases: [SwitchCase], defaultBody: [Statement]?)
    case breakStmt(label: String?)
    case continueStmt(label: String?)
    /// `label: statement` — the target an enclosed `break label` / `continue label`
    /// jumps to. The body is a single statement (usually a loop or a block).
    case labeled(label: String, body: Statement)
    case tryStmt(body: [Statement], catchName: String?, catchBody: [Statement]?, finallyBody: [Statement]?)
    /// A hoisted `function name(…) { … }` declaration.
    case functionDecl(FunctionDecl)
    case classDecl(ClassDecl)
    /// Destructuring binding: `const { a, b } = obj` / `const [x, y] = arr`.
    case destructuring(kind: VarKind, pattern: BindingPattern, value: Expression?)
    /// `import defaultName, { a, b as c }, * as ns from 'path'` (or side-effect `import 'path'`).
    case importDecl(path: String, defaultName: String?, namespace: String?, named: [ImportSpecifier])
    /// `export <decl>` / `export { a, b as c }` / `export default <expr>`.
    case exportDecl(declaration: Statement?, named: [ExportSpecifier], defaultValue: Expression?)
}

public struct ImportSpecifier: Equatable {
    public var imported: String
    public var local: String
    public init(imported: String, local: String) { self.imported = imported; self.local = local }
}

public struct ExportSpecifier: Equatable {
    public var local: String
    public var exported: String
    public init(local: String, exported: String) { self.local = local; self.exported = exported }
}

/// A destructuring binding target.
public indirect enum BindingPattern: Equatable {
    /// A leaf name with an optional `= default`.
    case identifier(name: String, defaultValue: Expression?)
    /// `{ key: target, … , ...rest }` — `key` is the source property.
    case object(properties: [ObjectPatternEntry], rest: String?)
    /// `[a, , b, ...rest]` — nil elements are holes (skipped).
    case array(elements: [BindingPattern?], rest: BindingPattern?)
}

public struct ObjectPatternEntry: Equatable {
    public var key: String
    public var target: BindingPattern
    public init(key: String, target: BindingPattern) { self.key = key; self.target = target }
}

public enum VarKind: Equatable { case const, letKind, varKind }

public struct SwitchCase: Equatable {
    public var test: Expression
    public var body: [Statement]
    public init(test: Expression, body: [Statement]) { self.test = test; self.body = body }
}

/// A `class` declaration. The constructor is the member named `constructor`;
/// other methods populate the prototype. `superName`, when set, is the base class
/// (`class X extends Base`).
public struct ClassDecl: Equatable {
    public var name: String
    public var superName: String?
    public var members: [ClassMember]
    public init(name: String, superName: String? = nil, members: [ClassMember]) {
        self.name = name
        self.superName = superName
        self.members = members
    }
}

/// Whether a member/entry is a plain value, a method (shorthand — dynamic `this`),
/// or an accessor.
public enum PropertyKind: Equatable { case normal, method, getter, setter }

public enum ClassMember: Equatable {
    /// A method. `computedKey` is set for `[expr]() {}` (evaluated at class-definition
    /// time), in which case `name` is empty.
    case method(name: String, isStatic: Bool, isAsync: Bool, kind: PropertyKind, parameters: [Parameter], body: [Statement], computedKey: Expression?)
    /// A field. `computedKey` is set for `[expr] = v`; `name` is empty then.
    case field(name: String, isStatic: Bool, value: Expression?, computedKey: Expression?)
}

public indirect enum Expression: Equatable {
    case number(Double)
    case string(String)
    /// A template literal: `quasis` are the literal text chunks and `expressions`
    /// the interpolated sub-expressions, interleaved (one more quasi than expression).
    case templateLiteral(quasis: [String], expressions: [Expression])
    /// A regular-expression literal `/pattern/flags`.
    case regex(pattern: String, flags: String)
    case boolean(Bool)
    case nullLiteral
    case undefinedLiteral
    case identifier(String)
    case binary(op: String, left: Expression, right: Expression)
    case unary(op: String, operand: Expression)
    case call(callee: Expression, arguments: [Expression])
    case member(object: Expression, property: String)
    case index(object: Expression, index: Expression)
    case ternary(condition: Expression, then: Expression, elseValue: Expression)
    case array([Expression])
    case object([ObjectEntry])
    /// `isArrow` is true for `=>` (lexical `this`), false for a `function(){}`
    /// expression (dynamic `this`, bound by the call). Both share this node.
    case arrow(parameters: [Parameter], body: ArrowBody, isAsync: Bool, isArrow: Bool)
    case awaitExpr(Expression)
    case newExpr(callee: String, arguments: [Expression])
    /// The base of a `?.` access. Evaluates to its operand; if that is null or
    /// undefined, the enclosing ``optionalChain`` short-circuits to `undefined`.
    case optionalLink(Expression)
    /// Boundary of a postfix chain containing at least one `?.` — where a
    /// short-circuit resolves to `undefined`. `a?.b.c` is one chain, so a nullish
    /// `a` yields `undefined` rather than failing on `.c`, exactly as in JS.
    case optionalChain(Expression)
    /// `...expr` inside an array or object literal. In an object literal it is
    /// carried as an entry keyed ``ObjectEntry/spreadKey``. Anywhere else it is
    /// invalid, and evaluators fail loud.
    case spread(Expression)
    /// `yield expr` / `yield* expr` / bare `yield`, only inside a generator body.
    /// `delegate` is the `yield*` form. The browser tier collects it eagerly; the
    /// transpiler and workflow interpreter fail loud.
    case yieldExpr(argument: Expression?, delegate: Bool)
    // Added for the browser rendering tier (mutation, `this`, user constructors).
    /// Assignment `target op= value` (`op` is `=`, `+=`, `??=`, …). `target` is an
    /// lvalue: an identifier, member, or index expression.
    case assign(op: String, target: Expression, value: Expression)
    /// `++`/`--`, prefix (`++x`) or postfix (`x++`), over an lvalue `target`.
    case update(op: String, prefix: Bool, target: Expression)
    case thisExpr
    /// `new callee(args)` where the callee is any expression (e.g. `new a.b.C()`
    /// or a user class). Bare-identifier `new` keeps the legacy ``newExpr`` so the
    /// workflow interpreter's `new Date()`/`new Error()` handling is untouched.
    case newExprDynamic(callee: Expression, arguments: [Expression])
    /// A comma sequence `a, b, c` — evaluates each, yields the last. Only produced
    /// where JS allows it (e.g. a C-for head), never where a comma is a separator.
    case sequence([Expression])
    /// `super` inside a class method: `super(...)` (base constructor) or
    /// `super.method(...)` (base method).
    case superExpr
    /// A tagged template `tag`…${x}…`` — calls `tag(quasis, ...expressions)`
    /// (`html`/`css`/`gql`/… rendering and DSLs).
    case taggedTemplate(tag: Expression, quasis: [String], expressions: [Expression])
}

public struct ObjectEntry: Equatable {
    public var key: String
    public var value: Expression
    /// `.getter`/`.setter` for `{ get x() {} }` / `{ set x(v) {} }`; else `.normal`
    /// (a plain property or a `{ foo() {} }` method).
    public var kind: PropertyKind = .normal
    /// A computed key `{ [expr]: value }` — evaluated at runtime for the key.
    public var computedKey: Expression? = nil
    /// Key under which a `...spread` entry is stored. Contains a control character,
    /// so no property name written in source can collide with it.
    public static let spreadKey = "\u{1}spread"
}

public indirect enum ArrowBody: Equatable {
    case expression(Expression)
    case block([Statement])
}

/// A compiler-stage error carrying a source position, for honest diagnostics.
public enum CompilerError: Error, CustomStringConvertible, Equatable {
    case lex(String, line: Int, column: Int)
    case parse(String, line: Int, column: Int)
    case sema(String)

    public var description: String {
        switch self {
        case let .lex(message, line, column): return "lex error \(line):\(column): \(message)"
        case let .parse(message, line, column): return "parse error \(line):\(column): \(message)"
        case let .sema(message): return "semantic error: \(message)"
        }
    }
}
