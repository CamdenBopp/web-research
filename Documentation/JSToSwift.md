# jstoswift

A JavaScript/TypeScript → **native Swift** transpiler. JS/TS goes in, ordinary
Swift comes out — and the generated code has **no JavaScript runtime dependency**:
no JavaScriptCore, no Node, no V8. You program against Swift, not a `JSValue`
foreign-function interface.

The rule, from the spec: *JavaScript and TypeScript are source languages, not
runtime dependencies. Preserve their semantics where required, but compile those
semantics into Swift and expose the strongest valid Swift abstraction at every
public boundary.*

```bash
swift run jstoswift transpile input.ts        # print generated Swift
swift run jstoswift inspect  input.ts         # feasibility / API-quality report
swift run jstoswift package  input.ts --module Pi --output ./PiSwift
swift run jstoswift expr "={{ \$json.total * 1.1 }}"   # compile an n8n expression to Swift
swift run jstoswift code "return items.map(i => i.json)"  # compile a Code-node body to Swift
```

## What it does today

```typescript
/** Adds two numbers. */
export function add(a: number, b: number): number { return a + b; }

export type Role = "user" | "assistant" | "tool";

export interface Tool {
    name: string;
    execute(args: ToolArguments): Promise<ToolResult>;
}
```

becomes

```swift
/// Adds two numbers.
public func add(_ a: Double, _ b: Double) -> Double { a + b }

public enum Role: String, Codable, Sendable {
    case user
    case assistant
    case tool
}

public protocol Tool: Sendable {
    var name: String { get }
    func execute(_ args: ToolArguments) async throws -> ToolResult
}
```

Native Swift can implement `Tool`; `Role` and recovered `struct`s are `Codable`.

**Phase 1 — typed lowering:** functions → Swift funcs (exports → `public`),
`number`→`Double`/`string`→`String`/`boolean`→`Bool`, arrays, `%`→`truncatingRemainder`,
`===`→`==`, `const`/`let`/`var` with inferred types, `if`/`else`, ternary, calls,
JSDoc → `///`. Untyped values degrade to a `JSValue` shim (only shipped when used),
never a wrong static type.

**Phase 2 — API recovery:** `interface` → `struct` (`Codable`, public init) or, when
it has methods, a `protocol`; `Promise<T>` → `async throws -> T`; optional props →
`?`; `Array<T>`/`Record<K,V>` → `[T]`/`[K:V]`; literal unions → raw-value `enum`s;
mixed unions → associated-value `enum`s.

**Phase 3 — dynamic runtime:** a Swift-only `JSValue` with JS coercion, member/index
access, operators, method calls, and `Math`/`JSON` globals — for code that can't be
statically typed. No JavaScript engine; shipped only when used.

**Phase 4 — closures & async:** arrow functions → `JSFunction` closures; array
higher-order methods (`map`/`filter`/`reduce`/`find`/`some`/`every`/`forEach`);
object literals; `await` → `async` functions. This is what makes n8n **Code-node
bodies** compile, not just expressions.

**Phase 5 — Node/global mappings:** `Object.keys`/`values`/`entries`, `console.log`
→ `print`, and `fetch` → `URLSession` (async). More Node modules (fs, Buffer) grow
the same registry.

## Compiling n8n expressions (no JavaScriptCore)

The reason this exists: n8n runs workflow expressions like `={{ $json.total * 1.1 }}`
in JavaScriptCore. `jstoswift expr` compiles them **ahead of time** to Swift instead:

```
$ jstoswift expr "={{ $json.amount >= 100 ? 'priority' : 'standard' }}"
func evaluate(_ ctx: [String: JSValue]) -> JSValue {
    ((ctx["$json"] ?? .undefined).member("amount").gte(JSValue.number(100)).isTruthy
        ? JSValue.string("priority") : JSValue.string("standard"))
}
```

The compiled binary runs as native Swift — `otool -L` shows **no JavaScriptCore
linked**. A bare `{{ … }}` keeps its real type; a mixed template yields a string,
matching n8n.

Code-node bodies compile too — closures and all:

```
$ jstoswift code "return items.filter(i => i.json.amount >= 100).map(i => i.json.customer.toUpperCase());"
func run(_ ctx: [String: JSValue]) -> JSValue {
    return (ctx["items"] ?? .undefined)
        .call("filter", [JSValue.function(JSFunction { _args in … })])
        .call("map",    [JSValue.function(JSFunction { _args in … })])
}
```

Compiled and run, this yields `ADA` — and the binary links no JavaScriptCore.

## Architecture

```
source → Lexer → Parser (AST) → API recovery ─┐
                              └→ body lowering ─┴→ CodeGen → Swift / SwiftPM
```

API recovery is a **separate stage** from body lowering — the spec's load-bearing
choice. It's what keeps the public surface strongly typed even when an
implementation must (later) be dynamic, instead of leaving you programming against
a giant `JSValue`.

Everything is Swift-native: a hand-written lexer and a recursive-descent + Pratt
parser. No `tsc`, no acorn, no Node.

## Efficiency

Generated typed code lowers to ordinary Swift machine code. Checked with the
`swiftdc` decompiler (`~/compiler`):

```
$ swiftdc disasm program --function add
genprog.add(Swift.Double, Swift.Double) -> Swift.Double:
  fadd  d0, d0, d1
  ret            ; return (arg0 + arg1)
```

One hardware add. No boxing, no ARC, no JavaScript.

## Status

32 tests (`swift test`), all end-to-end where it counts: typed functions, `Codable`
JSON decode, native Swift conforming to a translated `protocol`, n8n expressions and
Code-node bodies (closures, `map`/`filter`/`reduce`, object literals) evaluated as
compiled Swift, and `await fetch` compiling against `URLSession`. Efficiency is
checked by decompiling the built binary with `swiftdc` (`~/compiler`); the binaries
link no JavaScriptCore.

## Roadmap

Phase 6 — wire this into the n8n Swift port: compile each workflow's expressions and
Code nodes at import, replacing its `JavaScriptExpressionResolver`. Then Phase 7
(prototypes, CommonJS, regex, more Node modules) and Phase 8 (self-hosted).

See [SPEC.md](SPEC.md).
