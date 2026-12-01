// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPExecutor.swift
//  BrowserKit
//
//  RMATP §11: the normative execution order, and §13.4: validation that
//  completes before any execution.
//
//  The order below defines observable results, not execution strategy (§11.2).
//  Derived fields are materialized lazily per row rather than for all rows up
//  front, so a filter that discards 399,988 of 400,000 rows does not pay for
//  derivations it throws away — results are identical either way.
//

import Foundation

struct RMATPExecutor {

    let schema: RMATPSchema
    let resource: StoredResource
    let capabilities: RMATPCapabilities

    // MARK: - Entry point

    func execute(_ request: ProjectionRequest) throws -> ProjectionResult {
        // 1–3, plus every other pre-execution check, in the order of §13.4.
        let plan = try validate(request)

        // 2. Resolve collection scope.
        let rows = try resolveRows(collection: plan.collection)
        let collectionRowCount = rows.count
        guard collectionRowCount <= RMATPBounds.maxRowsScanned else {
            throw RMATPValidationFailure(errors: [
                .executionLimitExceeded(limit: "maxRowsScanned",
                                        detail: "\(collectionRowCount) rows exceeds \(RMATPBounds.maxRowsScanned).")
            ])
        }

        // 4 + 5. Derivations are row-local, so evaluating them alongside the
        // predicate for each row is indistinguishable from computing them all
        // first (§11.2) and avoids materializing discarded work.
        var evaluated: [EvaluatedRow] = []
        evaluated.reserveCapacity(rows.count)
        for (index, row) in rows.enumerated() {
            var evaluatedRow = EvaluatedRow(row: row, sourceOrder: index, derived: [:])
            try materializeDerived(&evaluatedRow, plan: plan)
            if let filter = plan.filter {
                guard try matches(filter, row: evaluatedRow, plan: plan) else { continue }
                evaluated.append(evaluatedRow)
            } else {
                evaluated.append(evaluatedRow)
            }
        }
        let matchedRows = evaluated.count

        // 6. Aggregates over `collection` or `filtered`.
        var aggregates: [(alias: String, value: RMATPValue)] = []
        if let section = plan.aggregate, section.scope != .windowed {
            let scopeRows: [EvaluatedRow]
            if section.scope == .collection {
                scopeRows = try rows.enumerated().map { index, row in
                    var evaluatedRow = EvaluatedRow(row: row, sourceOrder: index, derived: [:])
                    try materializeDerived(&evaluatedRow, plan: plan)
                    return evaluatedRow
                }
            } else {
                scopeRows = evaluated
            }
            aggregates = try computeAggregates(section, rows: scopeRows, plan: plan)
        }

        // 7. Sort — stable, so windowing over a sorted result is well defined.
        if !plan.sort.isEmpty {
            evaluated = stableSort(evaluated, keys: plan.sort, plan: plan)
        }

        // 8. Window.
        let windowed = applySelector(plan.selector, to: evaluated)

        // 9. Aggregates over `windowed`.
        if let section = plan.aggregate, section.scope == .windowed {
            aggregates = try computeAggregates(section, rows: windowed, plan: plan)
        }

        // 10–13. Project, convert, format, alias.
        var outputRows: [RMATPValue] = []
        var truncated = windowed.count > RMATPBounds.maxOutputRows
        var unavailable: Set<Address> = []
        var byteBudget = RMATPBounds.maxOutputBytes

        for row in windowed.prefix(RMATPBounds.maxOutputRows) {
            let projected = try project(row, plan: plan, unavailable: &unavailable)
            let encoded = RMATPJSON.encode(projected)
            // 14. Enforce output bounds. Truncating is reported, never silent.
            if encoded.utf8.count > byteBudget {
                truncated = true
                break
            }
            byteBudget -= encoded.utf8.count
            outputRows.append(projected)
        }

        var warnings: [String] = []
        if truncated {
            warnings.append("Output truncated at \(outputRows.count) rows by the runtime's output bounds.")
        }

        return ProjectionResult(
            namespace: schema.namespace,
            schemaRevision: schema.revision,
            resource: resource.identity.id,
            effectivePresentationContext: request.presentationContext,
            rows: outputRows,
            aggregates: aggregates,
            meta: .init(
                collectionRows: collectionRowCount,
                matchedRows: matchedRows,
                returnedRows: outputRows.count,
                truncated: truncated,
                unavailableAddresses: unavailable.sorted(),
                warnings: warnings
            )
        )
    }

    // MARK: - Plan

    /// A validated request: every address resolved, every operation checked.
    struct Plan {
        var collection: FieldSymbol?
        var filter: PredicateNode?
        var derive: [String: DerivedField] = [:]
        var deriveOrder: [String] = []
        var sort: [SortKey] = []
        var selector: RowSelector?
        var fields: [(alias: String, selection: FieldSelection)] = []
        var aggregate: AggregateSection?
        var context: PresentationContext
        var symbolsByAddress: [Address: FieldSymbol] = [:]
    }

    struct EvaluatedRow {
        var row: ResourceRow
        var sourceOrder: Int
        var derived: [String: RMATPValue]
    }

    // MARK: - Validation (§13.4)

    /// Reports every failure in one response rather than the first, since a
    /// small model repairs a list as cheaply as a single item. The *order* is
    /// normative so the first error returned is the most repairable.
    func validate(_ request: ProjectionRequest) throws -> Plan {
        var errors: [RMATPError] = []
        var plan = Plan(context: request.presentationContext)

        // 1. namespace and schema revision known
        if let namespace = request.namespace, namespace != schema.namespace {
            errors.append(.schemaRevisionUnknown(namespace: namespace.rawValue, revision: request.schemaRevision,
                                                 currentRevision: schema.revision))
        } else if let revision = request.schemaRevision, !schema.isKnownRevision(revision) {
            errors.append(.schemaRevisionUnknown(namespace: schema.namespace.rawValue, revision: revision,
                                                 currentRevision: schema.revision))
        }

        // 2. resource known and bound to that namespace
        if resource.identity.namespace != schema.namespace {
            errors.append(.unknownResource(id: request.resource.rawValue))
        }
        guard errors.isEmpty else { throw RMATPValidationFailure(errors: errors) }

        // 3. collection valid
        if let collectionAddress = request.collection {
            guard let symbol = schema.symbolTable.symbols[collectionAddress] else {
                throw RMATPValidationFailure(errors: [
                    .unknownAddress(requested: collectionAddress, namespace: schema.namespace,
                                    nearby: nearbyFields(to: collectionAddress, in: nil))
                ])
            }
            guard symbol.isCollection else {
                throw RMATPValidationFailure(errors: [
                    .unknownCollection(address: collectionAddress, availableCollections: visibleCollections())
                ])
            }
            plan.collection = symbol
        }
        let collectionAddress = plan.collection?.address

        // 4. every cited address exists, is not retired, belongs to the cited collection
        var citedAddresses: [Address] = []
        citedAddresses += request.fields.compactMap { entry in
            if case .address(let address) = entry.selection.source { return address }
            return nil
        }
        citedAddresses += request.derive.flatMap { $0.operands.compactMap(addressOf) }
        citedAddresses += collectAddresses(in: request.filter)
        citedAddresses += request.sort.compactMap { addressOf($0.field) }
        citedAddresses += request.aggregate?.values.compactMap { $0.spec.field.flatMap(addressOf) } ?? []

        var nullableAddresses: Set<Address> = []
        for entry in request.fields where entry.selection.onUnavailable == .null {
            if case .address(let address) = entry.selection.source { nullableAddresses.insert(address) }
        }

        for address in Set(citedAddresses).sorted() {
            guard let symbol = schema.symbolTable.symbols[address] else {
                errors.append(.unknownAddress(requested: address, namespace: schema.namespace,
                                              nearby: nearbyFields(to: address, in: collectionAddress)))
                continue
            }
            plan.symbolsByAddress[address] = symbol

            if symbol.lifecycle == .retired {
                errors.append(.addressRetired(address: address, path: symbol.canonicalPath.description))
                continue
            }
            if symbol.parentCollection != collectionAddress {
                errors.append(.addressOutsideCollection(
                    requested: address,
                    requestedCollection: collectionAddress,
                    actualCollection: symbol.parentCollection,
                    path: symbol.canonicalPath.description,
                    validFields: visibleFields(in: collectionAddress).map(\.address)
                ))
                continue
            }
            // A dormant field cited without opting into null fails closed.
            if symbol.lifecycle == .dormant, !nullableAddresses.contains(address) {
                errors.append(.fieldUnavailable(address: address,
                                                path: symbol.canonicalPath.description,
                                                nullable: symbol.schema.nullable))
            }
        }

        // 5. derived-field ids defined and unique; operand types compatible
        for derived in request.derive {
            if plan.derive[derived.id] != nil {
                errors.append(.aliasCollision(alias: derived.id))
                continue
            }
            guard capabilities.derivedOperations.contains(derived.operation) else {
                errors.append(.unsupportedOperation(operation: derived.operation.rawValue,
                                                    supported: capabilities.derivedOperations.map(\.rawValue)))
                continue
            }
            if derived.operation != .coalesce, derived.operation != .dateComponent {
                for operand in derived.operands {
                    guard let address = addressOf(operand), let symbol = plan.symbolsByAddress[address] else { continue }
                    let numeric = symbol.schema.types.contains(.number)
                    if !numeric {
                        errors.append(.typeMismatch(
                            address: address, expected: ["number"],
                            received: symbol.schema.types.map(\.rawValue).sorted().joined(separator: "|"),
                            detail: "\(derived.operation.rawValue) requires numeric operands."))
                    }
                }
            }
            plan.derive[derived.id] = derived
            plan.deriveOrder.append(derived.id)
        }

        // Derived references in filters, sorts, and fields must be defined.
        let definedDerived = Set(plan.deriveOrder)
        for ref in derivedReferences(in: request) where !definedDerived.contains(ref) {
            errors.append(.unknownDerivedField(id: ref, defined: plan.deriveOrder))
        }

        // 6. predicates advertised and type-compatible
        if let filter = request.filter {
            validatePredicate(filter, plan: plan, errors: &errors)
            plan.filter = filter
        }

        // 7. sort keys resolvable
        if !request.sort.isEmpty {
            if !capabilities.sortSupported {
                errors.append(.unsupportedOperation(operation: "sort", supported: []))
            } else if request.sort.count > capabilities.sortMaxKeys {
                errors.append(.unsupportedOperation(
                    operation: "sort(\(request.sort.count) keys)",
                    supported: ["sort(<=\(capabilities.sortMaxKeys) keys)"]))
            }
            plan.sort = request.sort
        }

        // 8. window and selector forms advertised and mutually exclusive
        if let selector = request.selector {
            guard capabilities.rowSelectors.contains(selector.form) else {
                errors.append(.unsupportedSelector(form: selector.form.rawValue,
                                                   supported: capabilities.rowSelectors.map(\.rawValue)))
                throw RMATPValidationFailure(errors: errors)
            }
            plan.selector = selector
        }

        // 9. units and formats advertised for each field's semantic type
        // 10. output aliases unique
        var seenAliases: Set<String> = []
        for entry in request.fields {
            if !seenAliases.insert(entry.alias).inserted {
                errors.append(.aliasCollision(alias: entry.alias))
            }
            validateSelection(entry.selection, plan: plan, errors: &errors)
            plan.fields.append(entry)
        }

        if let section = request.aggregate {
            for entry in section.values {
                if !seenAliases.insert(entry.alias).inserted {
                    errors.append(.aliasCollision(alias: entry.alias))
                }
                guard capabilities.aggregations.contains(entry.spec.operation) else {
                    errors.append(.unsupportedOperation(operation: entry.spec.operation.rawValue,
                                                        supported: capabilities.aggregations.map(\.rawValue)))
                    continue
                }
                if entry.spec.operation.requiresField, entry.spec.field == nil {
                    errors.append(.malformedRequest(detail: "Aggregation \(entry.spec.operation.rawValue) requires a field."))
                }
                if let field = entry.spec.field, let address = addressOf(field),
                   let symbol = plan.symbolsByAddress[address] {
                    validateUnit(entry.spec.unit, symbol: symbol, errors: &errors)
                    validateFormat(entry.spec.format, symbol: symbol, errors: &errors)
                }
            }
            plan.aggregate = section
        }

        guard errors.isEmpty else { throw RMATPValidationFailure(errors: errors) }
        return plan
    }

    private func validateSelection(_ selection: FieldSelection, plan: Plan, errors: inout [RMATPError]) {
        guard case .address(let address) = selection.source,
              let symbol = plan.symbolsByAddress[address] else {
            // Derived selections carry no schema-declared unit or format set;
            // they are validated against the runtime's global vocabulary.
            if let format = selection.format, format.isSpokenForm, selection.rendering == nil {
                errors.append(.unsupportedFormat(requested: format.rawValue, address: nil,
                                                 supported: [FormatToken.textPlain.rawValue]))
            }
            return
        }

        validateUnit(selection.unit, symbol: symbol, errors: &errors)
        validateFormat(selection.format, symbol: symbol, errors: &errors)

        if let rendering = selection.rendering {
            if rendering.spoken != nil, !capabilities.accessibilityRendering {
                // Advertising accessibilityRendering: false means rejecting the
                // request, never dropping the spoken form silently.
                errors.append(.unsupportedOperation(operation: "rendering.spoken", supported: []))
            }
            validateFormat(rendering.visual, symbol: symbol, errors: &errors)
            validateFormat(rendering.spoken, symbol: symbol, errors: &errors)
        }
    }

    private func validateUnit(_ unit: Unit?, symbol: FieldSymbol, errors: inout [RMATPError]) {
        guard let unit else { return }
        guard capabilities.unitConversion else {
            errors.append(.unsupportedOperation(operation: "unitConversion", supported: []))
            return
        }
        let supported = symbol.schema.supportedUnits
        guard supported.contains(unit) else {
            errors.append(.unsupportedUnit(requested: unit.rawValue, address: symbol.address,
                                           supported: supported.map(\.rawValue)))
            return
        }
        // A conversion needs a declared canonical unit to convert *from*;
        // inferring one from the field name at conversion time is prohibited.
        if symbol.schema.canonicalUnit == nil {
            errors.append(.unsupportedUnit(requested: unit.rawValue, address: symbol.address, supported: []))
        }
    }

    private func validateFormat(_ format: FormatToken?, symbol: FieldSymbol, errors: inout [RMATPError]) {
        guard let format else { return }
        let supported = symbol.schema.supportedFormats
        guard supported.contains(format) else {
            errors.append(.unsupportedFormat(requested: format.rawValue, address: symbol.address,
                                             supported: supported.map(\.rawValue)))
            return
        }
    }

    private func validatePredicate(_ node: PredicateNode, plan: Plan, errors: inout [RMATPError]) {
        switch node {
        case .all(let children), .any(let children):
            for child in children { validatePredicate(child, plan: plan, errors: &errors) }
        case .not(let child):
            validatePredicate(child, plan: plan, errors: &errors)
        case .leaf(let operation, let field, let value):
            guard capabilities.predicates.contains(operation) else {
                errors.append(.unsupportedPredicate(operation: operation.rawValue, address: addressOf(field),
                                                    supported: capabilities.predicates.map(\.rawValue)))
                return
            }
            guard let address = addressOf(field), let symbol = plan.symbolsByAddress[address] else { return }

            guard symbol.schema.supportedPredicates.contains(operation) else {
                errors.append(.unsupportedPredicate(operation: operation.rawValue, address: address,
                                                    supported: symbol.schema.supportedPredicates.map(\.rawValue)))
                return
            }
            guard operation.takesValue, let value else { return }

            // Values must be type-compatible; silent coercion produces empty
            // result sets that look like legitimate answers.
            if case .array(let items) = value, operation == .inSet {
                for item in items { checkOperandType(item, symbol: symbol, operation: operation, errors: &errors) }
            } else {
                checkOperandType(value, symbol: symbol, operation: operation, errors: &errors)
            }
        }
    }

    private func checkOperandType(_ value: RMATPValue, symbol: FieldSymbol,
                                  operation: PredicateOperation, errors: inout [RMATPError]) {
        let expected = symbol.schema.types.subtracting([.null])
        guard !expected.isEmpty else { return }

        let received: PrimitiveType
        switch value {
        case .null: return
        case .bool: received = .boolean
        case .integer, .double: received = .number
        case .string: received = .string
        case .array: received = .array
        case .object: received = .object
        }

        // Comparing a timestamp string against a string literal is fine; the
        // executor parses both sides. Everything else must match a known type.
        guard !expected.contains(received) else { return }
        errors.append(.typeMismatch(
            address: symbol.address,
            expected: expected.map(\.rawValue).sorted(),
            received: received.rawValue,
            detail: "\(operation.rawValue) on \(symbol.canonicalPath.description)."))
    }

    // MARK: - Row resolution

    /// Walks the collection's canonical path, expanding at each `[]` segment.
    /// Nested collections flatten across their parents, which keeps the row
    /// model uniform without a join.
    func resolveRows(collection: FieldSymbol?) throws -> [ResourceRow] {
        guard let collection else {
            // Root scope: exactly one row, so a non-tabular document is still
            // projectable without a special case.
            return [ResourceRow(value: resource.value, key: nil, index: 0)]
        }
        var rows: [ResourceRow] = []
        expand(resource.value, segments: collection.canonicalPath.segments[...], key: nil, into: &rows)
        return rows.enumerated().map { ResourceRow(value: $1.value, key: $1.key, index: $0) }
    }

    private func expand(_ value: RMATPValue, segments: ArraySlice<CanonicalPath.Segment>,
                        key: String?, into rows: inout [ResourceRow]) {
        guard let segment = segments.first else {
            rows.append(ResourceRow(value: value, key: key, index: rows.count))
            return
        }
        let rest = segments.dropFirst()

        switch segment {
        case .key(let name):
            guard let child = value.asObject?[name] else { return }
            expand(child, segments: rest, key: key, into: &rows)
        case .collection(let name):
            guard let child = value.asObject?[name] else { return }
            switch child {
            case .array(let items):
                for item in items { expand(item, segments: rest, key: nil, into: &rows) }
            case .object(let object):
                // Map-shaped: the key is data, carried alongside the row.
                for (elementKey, element) in object.entries {
                    expand(element, segments: rest, key: elementKey, into: &rows)
                }
            default:
                return
            }
        case .mapKey:
            guard let key else { return }
            expand(.string(key), segments: rest, key: key, into: &rows)
        }
    }

    /// Resolves one field inside a row, using the field's path relative to the
    /// collection's path. Overlay-declared synthetic fields (§14.5) have no
    /// path in the payload; their value comes from the row-local derivation
    /// phase instead.
    func value(of symbol: FieldSymbol, in row: EvaluatedRow, plan: Plan) -> RMATPValue {
        if symbol.syntheticDerivation != nil {
            return row.derived[Self.syntheticID(symbol.address)] ?? .null
        }
        return value(of: symbol, in: row.row, plan: plan)
    }

    static func syntheticID(_ address: Address) -> String { "overlay:\(address)" }

    func value(of symbol: FieldSymbol, in row: ResourceRow, plan: Plan) -> RMATPValue {
        let base = plan.collection?.canonicalPath ?? CanonicalPath()
        guard let relative = symbol.canonicalPath.relative(to: base) else { return .null }

        var current = row.value
        for segment in relative {
            switch segment {
            case .key(let name), .collection(let name):
                guard let child = current.asObject?[name] else { return .null }
                current = child
            case .mapKey:
                guard let key = row.key else { return .null }
                current = .string(key)
            }
        }
        return current
    }

    // MARK: - Derived fields (§10.4)

    private func materializeDerived(_ row: inout EvaluatedRow, plan: Plan) throws {
        for id in plan.deriveOrder {
            guard let definition = plan.derive[id] else { continue }
            row.derived[id] = try evaluate(definition, row: row, plan: plan)
        }
        // Overlay-declared synthetic fields (§14.5) evaluate in the same
        // row-local phase. Sorted by address so evaluation order is fixed.
        for symbol in plan.symbolsByAddress.values.sorted(by: { $0.address < $1.address }) {
            guard let derivation = symbol.syntheticDerivation else { continue }
            let operands = derivation.operands.compactMap { schema.symbolTable.address(for: $0) }
            let id = Self.syntheticID(symbol.address)
            let field = DerivedField(
                id: id,
                operation: derivation.operation,
                operands: operands.map { .address($0) },
                literal: derivation.literal.map { .double($0) }
            )
            row.derived[id] = try evaluate(field, row: row, plan: plan)
        }
    }

    private func evaluate(_ field: DerivedField, row: EvaluatedRow, plan: Plan) throws -> RMATPValue {
        func operandValue(_ ref: FieldRef) -> RMATPValue {
            switch ref {
            case .address(let address):
                guard let symbol = plan.symbolsByAddress[address] ?? schema.symbolTable.symbols[address] else {
                    return .null
                }
                return value(of: symbol, in: row, plan: plan)
            case .derived(let id):
                return row.derived[id] ?? .null
            }
        }

        let values = field.operands.map(operandValue)

        switch field.operation {
        case .coalesce:
            return values.first(where: { !$0.isNull }) ?? .null

        case .dateComponent:
            guard let text = values.first?.asString, let date = RMATPTemporal.parse(text) else { return .null }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = plan.context.resolvedTimeZone
            let components = calendar.dateComponents(
                [.year, .month, .day, .hour, .minute, .weekday], from: date)
            switch field.component ?? "hour" {
            case "year": return components.year.map { .integer(Int64($0)) } ?? .null
            case "month": return components.month.map { .integer(Int64($0)) } ?? .null
            case "day": return components.day.map { .integer(Int64($0)) } ?? .null
            case "minute": return components.minute.map { .integer(Int64($0)) } ?? .null
            case "weekday": return components.weekday.map { .integer(Int64($0)) } ?? .null
            default: return components.hour.map { .integer(Int64($0)) } ?? .null
            }

        case .roundTo:
            guard let number = values.first?.asDouble else { return .null }
            let places = field.literal?.asDouble ?? 0
            let factor = pow(10.0, places)
            let rounded = (number * factor).rounded() / factor
            return places <= 0 ? .integer(Int64(rounded)) : .double(rounded)

        case .add, .subtract, .multiply, .divide:
            var numbers = values.compactMap(\.asDouble)
            if let literal = field.literal?.asDouble { numbers.append(literal) }
            // A missing operand makes the result unknown, not zero.
            guard numbers.count >= 2, numbers.count == values.count + (field.literal == nil ? 0 : 1) else {
                return .null
            }
            var accumulator = numbers[0]
            for operand in numbers.dropFirst() {
                switch field.operation {
                case .add: accumulator += operand
                case .subtract: accumulator -= operand
                case .multiply: accumulator *= operand
                case .divide:
                    guard operand != 0 else { return .null }
                    accumulator /= operand
                default: break
                }
            }
            if accumulator == accumulator.rounded(), abs(accumulator) < 1e15 {
                return .integer(Int64(accumulator))
            }
            return .double(accumulator)
        }
    }

    // MARK: - Predicates (§10.3)

    private func matches(_ node: PredicateNode, row: EvaluatedRow, plan: Plan) throws -> Bool {
        switch node {
        case .all(let children):
            for child in children where try !matches(child, row: row, plan: plan) { return false }
            return true
        case .any(let children):
            for child in children where try matches(child, row: row, plan: plan) { return true }
            return children.isEmpty
        case .not(let child):
            return try !matches(child, row: row, plan: plan)
        case .leaf(let operation, let field, let operand):
            let fieldValue = resolve(field, row: row, plan: plan)
            return evaluate(operation, fieldValue: fieldValue, operand: operand, context: plan.context)
        }
    }

    private func resolve(_ ref: FieldRef, row: EvaluatedRow, plan: Plan) -> RMATPValue {
        switch ref {
        case .address(let address):
            guard let symbol = plan.symbolsByAddress[address] ?? schema.symbolTable.symbols[address] else {
                return .null
            }
            return value(of: symbol, in: row, plan: plan)
        case .derived(let id):
            return row.derived[id] ?? .null
        }
    }

    private func evaluate(_ operation: PredicateOperation, fieldValue: RMATPValue,
                          operand: RMATPValue?, context: PresentationContext) -> Bool {
        switch operation {
        case .isNull: return fieldValue.isNull
        case .isNotNull: return !fieldValue.isNull

        case .atOrAfterEvaluationTime, .beforeEvaluationTime:
            guard let text = fieldValue.asString, let date = RMATPTemporal.parse(text) else { return false }
            return operation == .atOrAfterEvaluationTime
                ? date >= context.evaluationTime
                : date < context.evaluationTime

        case .equals, .notEquals:
            guard let operand else { return false }
            let equal = looselyEqual(fieldValue, operand)
            return operation == .equals ? equal : !equal

        case .inSet:
            guard case .array(let items)? = operand else { return false }
            return items.contains { looselyEqual(fieldValue, $0) }

        case .contains:
            guard let haystack = fieldValue.asString, let needle = operand?.asString else { return false }
            return haystack.localizedCaseInsensitiveContains(needle)

        case .greaterThan, .greaterThanOrEqual, .lessThan, .lessThanOrEqual:
            guard let operand, let ordering = compare(fieldValue, operand) else { return false }
            switch operation {
            case .greaterThan: return ordering > 0
            case .greaterThanOrEqual: return ordering >= 0
            case .lessThan: return ordering < 0
            default: return ordering <= 0
            }
        }
    }

    private func looselyEqual(_ lhs: RMATPValue, _ rhs: RMATPValue) -> Bool {
        if lhs == rhs { return true }
        // Integer 1 and double 1.0 are the same value; a JSON codec choice
        // must not change which rows match.
        if let left = lhs.asDouble, let right = rhs.asDouble { return left == right }
        return false
    }

    /// Returns -1/0/1, or nil when the pair is not comparable.
    private func compare(_ lhs: RMATPValue, _ rhs: RMATPValue) -> Int? {
        if let left = lhs.asDouble, let right = rhs.asDouble {
            return left < right ? -1 : (left > right ? 1 : 0)
        }
        if let left = lhs.asString, let right = rhs.asString {
            // Timestamps compare as instants, not as text, so offsets don't lie.
            if let leftDate = RMATPTemporal.parse(left), let rightDate = RMATPTemporal.parse(right) {
                return leftDate < rightDate ? -1 : (leftDate > rightDate ? 1 : 0)
            }
            return left < right ? -1 : (left > right ? 1 : 0)
        }
        if let left = lhs.asBool, let right = rhs.asBool {
            return left == right ? 0 : (right ? -1 : 1)
        }
        return nil
    }

    // MARK: - Sorting (§11.3)

    /// Stable: rows comparing equal on all keys retain source order. Without
    /// this, offset/count pagination over a sorted result is not well defined.
    ///
    /// Stability comes from the source-order tiebreak, not from the sorting
    /// algorithm — Swift's `sorted(by:)` is not documented as stable, so the
    /// comparator is made a total order instead of relying on it.
    private func stableSort(_ rows: [EvaluatedRow], keys: [SortKey], plan: Plan) -> [EvaluatedRow] {
        rows.sorted { left, right in
            for key in keys {
                let leftValue = resolve(key.field, row: left, plan: plan)
                let rightValue = resolve(key.field, row: right, plan: plan)

                let ordering = key.nullOrdering ?? (key.direction == .descending ? .nullsLast : .nullsFirst)
                if leftValue.isNull || rightValue.isNull {
                    if leftValue.isNull && rightValue.isNull { continue }
                    let nullFirst = ordering == .nullsFirst
                    return leftValue.isNull ? nullFirst : !nullFirst
                }

                guard let comparison = compare(leftValue, rightValue), comparison != 0 else { continue }
                return key.direction == .ascending ? comparison < 0 : comparison > 0
            }
            return left.sourceOrder < right.sourceOrder
        }
    }

    // MARK: - Windowing (§10.6)

    private func applySelector(_ selector: RowSelector?, to rows: [EvaluatedRow]) -> [EvaluatedRow] {
        guard let selector else { return rows }
        switch selector {
        case .offsetCount(let offset, let count):
            guard offset < rows.count else { return [] }
            return Array(rows[offset...].prefix(max(0, count)))
        case .first(let count):
            return Array(rows.prefix(max(0, count)))
        case .last(let count):
            return Array(rows.suffix(max(0, count)))
        case .range(let from, let through):
            guard from <= through, from < rows.count else { return [] }
            let upper = min(through, rows.count - 1)
            return Array(rows[from...upper])
        }
    }

    // MARK: - Aggregates (§10.5)

    private func computeAggregates(_ section: AggregateSection, rows: [EvaluatedRow],
                                   plan: Plan) throws -> [(alias: String, value: RMATPValue)] {
        var results: [(alias: String, value: RMATPValue)] = []

        for entry in section.values {
            let spec = entry.spec
            if spec.operation == .count {
                results.append((entry.alias, .integer(Int64(rows.count))))
                continue
            }
            guard let field = spec.field else {
                results.append((entry.alias, .null))
                continue
            }

            let values = rows.map { resolve(field, row: $0, plan: plan) }.filter { !$0.isNull }
            var result: RMATPValue = .null

            switch spec.operation {
            case .count:
                result = .integer(Int64(rows.count))
            case .distinctCount:
                result = .integer(Int64(Set(values.compactMap(\.scalarDescription)).count))
            case .modeValue:
                var counts: [String: (value: RMATPValue, count: Int)] = [:]
                for value in values {
                    guard let key = value.scalarDescription else { continue }
                    counts[key] = (value, (counts[key]?.count ?? 0) + 1)
                }
                // Ties resolve to the first-seen value, so the result is stable.
                let ordered = values.compactMap(\.scalarDescription)
                if let best = ordered.max(by: { (counts[$0]?.count ?? 0) < (counts[$1]?.count ?? 0) }) {
                    result = counts[best]?.value ?? .null
                }
            case .min, .max:
                // Folded rather than sorted: `compare` returns nil for
                // incomparable pairs, and a comparator that answers "false" to
                // those is not a strict weak ordering.
                let wantLower = spec.operation == .min
                result = values.reduce(RMATPValue.null) { best, candidate in
                    guard !best.isNull else { return candidate }
                    guard let ordering = compare(candidate, best) else { return best }
                    return (wantLower ? ordering < 0 : ordering > 0) ? candidate : best
                }
            case .sum, .average:
                let numbers = values.compactMap(\.asDouble)
                guard !numbers.isEmpty else { break }
                let total = numbers.reduce(0, +)
                let value = spec.operation == .sum ? total : total / Double(numbers.count)
                result = value == value.rounded() && abs(value) < 1e15 ? .integer(Int64(value)) : .double(value)
            }

            // Aggregates take the same unit conversion and formatting path as
            // projected fields.
            if let address = addressOf(field), let symbol = plan.symbolsByAddress[address] {
                result = convertIfNeeded(result, symbol: symbol, requested: spec.unit, context: plan.context).value
                if let format = spec.format {
                    let unit = spec.unit ?? symbol.schema.canonicalUnit
                    result = RMATPFormatting.format(result, token: format, unit: unit, context: plan.context) ?? result
                }
            }
            results.append((entry.alias, result))
        }
        return results
    }

    // MARK: - Projection (steps 10–13)

    private func project(_ row: EvaluatedRow, plan: Plan, unavailable: inout Set<Address>) throws -> RMATPValue {
        var object = RMATPObject()

        for entry in plan.fields {
            let selection = entry.selection
            var value: RMATPValue
            var symbol: FieldSymbol?

            switch selection.source {
            case .address(let address):
                guard let resolved = plan.symbolsByAddress[address] else {
                    object[entry.alias] = .null
                    continue
                }
                symbol = resolved
                if resolved.lifecycle == .dormant {
                    unavailable.insert(address)
                    object[entry.alias] = .null
                    continue
                }
                value = self.value(of: resolved, in: row, plan: plan)
            case .derived(let id):
                value = row.derived[id] ?? .null
            }

            // 11. Convert units.
            var effectiveUnit = selection.unit
            if let symbol {
                let converted = convertIfNeeded(value, symbol: symbol, requested: selection.unit, context: plan.context)
                value = converted.value
                effectiveUnit = converted.unit
            }

            // 12. Format and produce accessibility renderings.
            object[entry.alias] = renderValue(value, selection: selection, unit: effectiveUnit, context: plan.context)
        }
        return .object(object)
    }

    /// Applies the requested unit, or the presentation context's unit system
    /// when the field has a canonical unit and the caller expressed a system
    /// preference rather than a per-field unit.
    private func convertIfNeeded(_ value: RMATPValue, symbol: FieldSymbol,
                                 requested: Unit?, context: PresentationContext) -> (value: RMATPValue, unit: Unit?) {
        guard let canonical = symbol.schema.canonicalUnit else { return (value, requested) }

        var target = requested
        if target == nil, context.unitSystem != .canonical {
            target = Unit.preferred(for: canonical.dimension, system: context.unitSystem) ?? canonical
        }
        guard let target, target != canonical else { return (value, target ?? canonical) }
        guard let number = value.asDouble,
              let converted = RMATPFormatting.convert(number, from: canonical, to: target) else {
            return (value, canonical)
        }
        return (.double(converted), target)
    }

    /// §12.4 serialization rules: a field with only `format` or only
    /// `rendering.visual` is a bare scalar; a field with `rendering.spoken`
    /// becomes an object with `value` and `accessibilityValue`.
    private func renderValue(_ value: RMATPValue, selection: FieldSelection,
                             unit: Unit?, context: PresentationContext) -> RMATPValue {
        let visualToken = selection.rendering?.visual ?? selection.format
        let visual = visualToken
            .flatMap { RMATPFormatting.format(value, token: $0, unit: unit, context: context) }
            ?? naturalValue(value, unit: unit, context: context)

        guard let spokenToken = selection.rendering?.spoken else { return visual }
        let spoken = RMATPFormatting.format(value, token: spokenToken, unit: unit, context: context)
            ?? visual
        return .object(RMATPObject([
            ("value", visual),
            ("accessibilityValue", spoken),
        ]))
    }

    /// No format requested: the value passes through, with converted numbers
    /// tidied so a unit conversion doesn't leak float noise into the result.
    private func naturalValue(_ value: RMATPValue, unit: Unit?, context: PresentationContext) -> RMATPValue {
        guard case .double(let number) = value else { return value }
        let rounded = (number * 1_000_000).rounded() / 1_000_000
        return rounded == rounded.rounded() ? .integer(Int64(rounded)) : .double(rounded)
    }

    // MARK: - Helpers

    private func addressOf(_ ref: FieldRef) -> Address? {
        if case .address(let address) = ref { return address }
        return nil
    }

    private func collectAddresses(in node: PredicateNode?) -> [Address] {
        guard let node else { return [] }
        switch node {
        case .all(let children), .any(let children):
            return children.flatMap(collectAddresses)
        case .not(let child):
            return collectAddresses(in: child)
        case .leaf(_, let field, _):
            return addressOf(field).map { [$0] } ?? []
        }
    }

    private func derivedReferences(in request: ProjectionRequest) -> [String] {
        var references: [String] = []
        func walk(_ node: PredicateNode?) {
            guard let node else { return }
            switch node {
            case .all(let children), .any(let children): children.forEach(walk)
            case .not(let child): walk(child)
            case .leaf(_, let field, _):
                if case .derived(let id) = field { references.append(id) }
            }
        }
        walk(request.filter)
        for key in request.sort { if case .derived(let id) = key.field { references.append(id) } }
        for entry in request.fields { if case .derived(let id) = entry.selection.source { references.append(id) } }
        for entry in request.aggregate?.values ?? [] {
            if case .derived(let id)? = entry.spec.field { references.append(id) }
        }
        for derived in request.derive {
            for operand in derived.operands { if case .derived(let id) = operand { references.append(id) } }
        }
        return references
    }

    private func visibleFields(in collection: Address?) -> [FieldSymbol] {
        schema.symbolTable.fields(in: collection).filter { !$0.schema.sensitive && $0.lifecycle != .retired }
    }

    private func visibleCollections() -> [FieldReference] {
        schema.symbolTable.collections.filter { !$0.schema.sensitive }.map(FieldReference.init)
    }

    /// Nearby fields for a one-turn repair. Sensitive fields are excluded —
    /// a `nearbyFields` list would otherwise leak column names from a hidden
    /// region of the schema (§16).
    private func nearbyFields(to address: Address, in collection: Address?) -> [FieldReference] {
        let candidates = collection == nil
            ? schema.symbolTable.orderedSymbols.filter { !$0.schema.sensitive && !$0.isCollection }
            : visibleFields(in: collection)

        return candidates
            .sorted { lhs, rhs in
                let leftDistance = lhs.address > address ? lhs.address - address : address - lhs.address
                let rightDistance = rhs.address > address ? rhs.address - address : address - rhs.address
                return leftDistance == rightDistance ? lhs.address < rhs.address : leftDistance < rightDistance
            }
            .prefix(RMATPBounds.maxNearbyFields)
            .map(FieldReference.init)
    }
}

// MARK: - Rows

/// One row of a collection. `key` carries the object key of a map-shaped
/// collection so the synthetic `$key` field can resolve.
struct ResourceRow: Sendable {
    let value: RMATPValue
    let key: String?
    let index: Int
}
