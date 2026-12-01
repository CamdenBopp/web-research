# jstoswift — specification (distilled)

Full design was authored as a 120-section spec; this is the working distillation.
The core principle governs everything:

> JavaScript and TypeScript are **source languages, not runtime dependencies**.
> Preserve their semantics where required, but compile those semantics into Swift
> and expose the strongest valid Swift abstraction at every public boundary.

## Load-bearing design rules

1. **Implementation semantics vs. public API semantics are separate stages.**
   Generated internals may be dynamic; the public surface must be strongly typed.
   Without this separation you get valid Swift that is still a `JSValue` API.
2. **Strongest valid type wins.** Recover the best Swift type from TS declarations
   and inference; fall back to the `JSValue` runtime only when nothing stronger is
   provable. A wrong static type is worse than an honest dynamic one.
3. **No JavaScript runtime, ever, in output.** No JavaScriptCore/Node/V8/QuickJS.
   The compiler front end is Swift-native too (no `tsc`/acorn).
4. **Preserve observable distinctions.** `null` vs `undefined`, UTF-16 string
   indexing, `NaN`/±0, IEEE-754 doubles, exception propagation, iteration order.
5. **Fail loud.** An unsupported construct emits a diagnostic; it never silently
   changes behavior.
6. **Deterministic output** for clean diffs and reproducible builds.

## Type mapping (baseline)

`number`→`Double`, `string`→`String`, `boolean`→`Bool`, `T[]`/`Array<T>`→`[T]`,
`Record<K,V>`/`Map`→`[K:V]`, `Promise<T>`→`async throws -> T`, `T | undefined`→`T?`,
literal union→`enum`, `interface`→`struct`/`protocol`, `class`→`class`,
`unknown`/`any`→`JSValue`, `void`→`Void`.

## Compatibility levels

- **L0 Typed subset** — highly typed TS, straightforward semantics. ← current
- **L1 Common app TS** — async, closures, classes, collections, optional chaining,
  common Node APIs.
- **L2 General modern JS** — dynamic objects, prototypes, coercion.
- **L3 Advanced dynamic JS** — obscure semantics.

## Phase roadmap and status

| Phase | Scope | Status |
| --- | --- | --- |
| 1 | Skeleton: lexer, parser, IR, Swift codegen, SwiftPM emit; typed functions | **done** |
| 2 | API recovery: interfaces→struct/protocol, unions→enum, Promise→async, generics | **done** |
| 3 | Dynamic runtime: `JSValue` coercion, member/index, operators, methods, Math/JSON | **done** |
| — | n8n expression compilation (`={{…}}` → Swift, via the dynamic runtime) | **done** |
| 4 | Closures/async: arrows→JSFunction, array HOFs, object literals, await→async | **done** |
| 5 | Node/global mappings: Object.*, console→print, fetch→URLSession (fs/Buffer next) | partial |
| 6 | A real project (Pi-style agent framework; n8n nodes + AOT-compiled expressions) | todo |
| 7 | Prototypes, CommonJS, regex edges, reflection, dynamic import | todo |
| 8 | Self-hosted toolchain | todo |

## The n8n case (from the spec, §65–66, §106)

A workflow engine that runs *arbitrary user JavaScript* can't keep that at runtime
without a JS engine. The policy here: **compile expression strings and Code-node
bodies ahead of time** (at workflow import) into Swift, rather than evaluating them
in JavaScriptCore. Truly runtime-generated `eval(networkResponse)` stays
unsupported with a diagnostic.

Implemented: `ExpressionCompiler` turns `={{ … }}` strings into a Swift
`(_ ctx: [String: JSValue]) -> JSValue` function over the dynamic runtime. Verified
that the compiled binary links no JavaScriptCore. Next: point this at the n8n Swift
port to replace its `JavaScriptExpressionResolver` and Code/Function nodes.

## Testing

Golden output + **differential/behavioral**: the generated Swift must compile and
run to the same observable result. Efficiency is checked by decompiling the built
binary with `swiftdc` (`~/compiler`) — typed code must lower to ordinary native
Swift, no `JSValue` boxing.
