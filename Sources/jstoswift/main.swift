// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import JSToSwiftKit

func usage() {
    print("""
    jstoswift — JavaScript/TypeScript → native Swift

    Usage:
      jstoswift transpile <input.ts>                 print generated Swift
      jstoswift inspect <input.ts>                   feasibility / API-quality report
      jstoswift package <input.ts> --module <Name> --output <dir>
      jstoswift expr "={{ $json.x * 2 }}" [--runtime] compile an n8n expression to Swift
      jstoswift code "return items.map(...)" [--runtime] compile a Code-node body to Swift
    """)
}

func readSource(_ path: String) -> String {
    guard let text = try? String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8) else {
        FileHandle.standardError.write(Data("error: cannot read \(path)\n".utf8))
        exit(1)
    }
    return text
}

func option(_ name: String, in args: [String]) -> String? {
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return args[index + 1]
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { usage(); exit(2) }
let rest = Array(arguments.dropFirst())

do {
    switch command {
    case "transpile":
        guard let input = rest.first else { usage(); exit(2) }
        print(try Transpiler().transpile(readSource(input)).swift, terminator: "")

    case "inspect":
        guard let input = rest.first else { usage(); exit(2) }
        print(try Transpiler().inspect(readSource(input)))

    case "package":
        guard let input = rest.first,
              let module = option("--module", in: rest),
              let output = option("--output", in: rest) else {
            usage(); exit(2)
        }
        try Transpiler().emitPackage(source: readSource(input), moduleName: module,
                                     into: URL(fileURLWithPath: output))
        print("wrote \(module) package to \(output)")

    case "expr":
        guard let expression = rest.first else { usage(); exit(2) }
        if rest.contains("--runtime") { print(JSRuntime.source); print("") }
        print(try ExpressionCompiler.compileFunction(expression))

    case "code":
        guard let body = rest.first else { usage(); exit(2) }
        if rest.contains("--runtime") { print(JSRuntime.source); print("") }
        print(try ExpressionCompiler.compileCode(body))

    case "help", "-h", "--help":
        usage()

    default:
        FileHandle.standardError.write(Data("error: unknown command \"\(command)\"\n".utf8))
        exit(2)
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
