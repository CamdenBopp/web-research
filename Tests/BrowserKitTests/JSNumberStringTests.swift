// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

final class JSNumberStringTests: XCTestCase {
    func testLargeNumbersAndNotationBoundaries() {
        let cases: [(Double, String)] = [
            (0, "0"), (-0.0, "0"), (42, "42"), (-42, "-42"),
            (1e19, "10000000000000000000"), (1e20, "100000000000000000000"),
            (-1e20, "-100000000000000000000"), (1e21, "1e+21"),
            (Double(Int64.max), "9223372036854776000"),
            (Double(Int64.min), "-9223372036854776000"),
            (1e-6, "0.000001"), (1e-7, "1e-7"),
            (Double.greatestFiniteMagnitude, "1.7976931348623157e+308"),
            (Double.leastNonzeroMagnitude, "5e-324")
        ]
        for (value, expected) in cases { XCTAssertEqual(JSValue.numberToString(value), expected) }
    }

    func testPageJSONSerializationDoesNotTrap() async throws {
        let interpreter = JSInterpreter()
        try await interpreter.run(source: "var result = JSON.stringify({id: 1e20, nested: [9223372036854775808, -1e20]});")
        guard case let .string(result) = interpreter.lookup("result") else { return XCTFail("No JSON result") }
        let decoded = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
        XCTAssertEqual((decoded?["id"] as? NSNumber)?.doubleValue, 1e20)
        XCTAssertEqual((decoded?["nested"] as? [NSNumber])?.map(\.doubleValue), [Double(Int64.max), -1e20])
    }
}
