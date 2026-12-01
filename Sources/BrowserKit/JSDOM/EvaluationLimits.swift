// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  EvaluationLimits.swift
//  BrowserKit — JSDOM tier
//
//  Bounded work: a valid-looking script must never hang the reader. Every
//  statement and loop turn spends a step; timers, microtasks, script bytes, and
//  network calls are all capped. Exhaustion is a loud diagnostic, not a stall.
//

import Foundation

struct EvaluationLimits: Sendable {
    /// Max interpreter steps (statements + loop iterations) before aborting.
    var maxSteps: Int = 2_000_000
    /// Wall-clock ceiling for a whole render.
    var maxDuration: TimeInterval = 5.0
    /// Largest single script (inline or fetched) that will be executed, in bytes.
    var maxScriptBytes: Int = 2_000_000
    /// Max external scripts fetched for one page.
    var maxExternalScripts: Int = 12
    /// Max `fetch`/XHR calls a page's scripts may make.
    var maxNetworkCalls: Int = 8
    /// Max timer/microtask callbacks drained by the event loop.
    var maxEventLoopTurns: Int = 5_000
    /// Max nested user-function calls. Each JS call is a nested Swift async frame,
    /// so runaway recursion would overflow the native stack (a crash) long before
    /// the step budget — this fails it loud first, well under the stack ceiling.
    var maxCallDepth: Int = 2_000

    static let `default` = EvaluationLimits()
    /// A tighter profile for untrusted live pages.
    static let strict = EvaluationLimits(maxSteps: 500_000, maxDuration: 2.0,
                                         maxExternalScripts: 6, maxNetworkCalls: 4)
}

/// Thrown when a limit is hit; surfaced to the caller as a diagnostic.
struct EvaluationLimitExceeded: Error, CustomStringConvertible {
    let reason: String
    var description: String { "evaluation limit exceeded: \(reason)" }
}
