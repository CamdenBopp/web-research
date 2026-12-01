// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPErrors.swift
//  BrowserKit
//
//  RMATP §13.2–13.3: a closed error vocabulary where every case carries the
//  smallest useful correction context.
//
//  Every round trip is expensive on a small model. An error that only names
//  what went wrong costs an inspection pass; an error that also names the
//  nearby addresses, the valid formats, or the fields that *are* in the cited
//  collection lets the model repair in one turn.
//

import Foundation

// MARK: - Bounds (§6.6, §16)

public enum RMATPBounds {
    // Manifest
    public static let maxListedPaths = 2048
    public static let maxPathLength = 512
    public static let maxDepth = 16
    public static let maxRichMetadataEntries = 50
    public static let maxSampleValues = 5
    public static let maxEnumDomainSize = 64

    // Map-shape detection (§5.5)
    public static let mapKeyThreshold = 8
    public static let mapHomogeneityThreshold = 0.9

    // Execution (§16)
    public static let maxRowsScanned = 500_000
    public static let maxOutputRows = 1_000
    public static let maxOutputBytes = 512 * 1024
    public static let maxNearbyFields = 6
    public static let maxSearchResults = 50
}

// MARK: - Errors

public enum RMATPError: LocalizedError, Sendable {
    case unknownAddress(requested: Address, namespace: NamespaceID, nearby: [FieldReference])
    case addressRetired(address: Address, path: String)
    case fieldUnavailable(address: Address, path: String, nullable: Bool)
    case addressOutsideCollection(requested: Address, requestedCollection: Address?,
                                  actualCollection: Address?, path: String,
                                  validFields: [Address])
    case unknownCollection(address: Address, availableCollections: [FieldReference])
    case unknownDerivedField(id: String, defined: [String])
    case unsupportedPredicate(operation: String, address: Address?, supported: [String])
    case unsupportedSelector(form: String, supported: [String])
    case unsupportedFormat(requested: String, address: Address?, supported: [String])
    case unsupportedUnit(requested: String, address: Address?, supported: [String])
    case unsupportedOperation(operation: String, supported: [String])
    case typeMismatch(address: Address?, expected: [String], received: String, detail: String)
    case aliasCollision(alias: String)
    case schemaRevisionUnknown(namespace: String, revision: Int?, currentRevision: Int?)
    case symbolBudgetExceeded(namespace: NamespaceID, budget: Int)
    case resultTooLarge(limit: Int, detail: String)
    case executionLimitExceeded(limit: String, detail: String)
    case unknownResource(id: String)
    case malformedRequest(detail: String)

    public var code: String {
        switch self {
        case .unknownAddress: return "unknownAddress"
        case .addressRetired: return "addressRetired"
        case .fieldUnavailable: return "fieldUnavailable"
        case .addressOutsideCollection: return "addressOutsideCollection"
        case .unknownCollection: return "unknownCollection"
        case .unknownDerivedField: return "unknownDerivedField"
        case .unsupportedPredicate: return "unsupportedPredicate"
        case .unsupportedSelector: return "unsupportedSelector"
        case .unsupportedFormat: return "unsupportedFormat"
        case .unsupportedUnit: return "unsupportedUnit"
        case .unsupportedOperation: return "unsupportedOperation"
        case .typeMismatch: return "typeMismatch"
        case .aliasCollision: return "aliasCollision"
        case .schemaRevisionUnknown: return "schemaRevisionUnknown"
        case .symbolBudgetExceeded: return "symbolBudgetExceeded"
        case .resultTooLarge: return "resultTooLarge"
        case .executionLimitExceeded: return "executionLimitExceeded"
        case .unknownResource: return "unknownResource"
        case .malformedRequest: return "malformedRequest"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .unknownAddress(let requested, let namespace, _):
            return "Address \(requested) was never allocated in \(namespace.rawValue)."
        case .addressRetired(let address, let path):
            return "Address \(address) (\(path)) is retired."
        case .fieldUnavailable(let address, let path, _):
            return "Address \(address) (\(path)) is absent from this resource."
        case .addressOutsideCollection(let requested, _, _, let path, _):
            return "Address \(requested) (\(path)) belongs to a different collection."
        case .unknownCollection(let address, _):
            return "Address \(address) is not a collection."
        case .unknownDerivedField(let id, _):
            return "Derived field \"\(id)\" is not defined in this request."
        case .unsupportedPredicate(let operation, _, _):
            return "Predicate \"\(operation)\" is not advertised here."
        case .unsupportedSelector(let form, _):
            return "Row selector \"\(form)\" is not advertised here."
        case .unsupportedFormat(let requested, _, _):
            return "Format \"\(requested)\" is not advertised for this field."
        case .unsupportedUnit(let requested, _, _):
            return "Unit \"\(requested)\" is not advertised for this field."
        case .unsupportedOperation(let operation, _):
            return "Operation \"\(operation)\" is not advertised here."
        case .typeMismatch(_, let expected, let received, let detail):
            return "Type mismatch: expected \(expected.joined(separator: " or ")), received \(received). \(detail)"
        case .aliasCollision(let alias):
            return "Output alias \"\(alias)\" is used more than once."
        case .schemaRevisionUnknown(let namespace, let revision, _):
            if let revision {
                return "Schema revision \(revision) was never issued for \(namespace)."
            }
            return "Namespace \(namespace) is unknown to this runtime."
        case .symbolBudgetExceeded(let namespace, let budget):
            return "Namespace \(namespace.rawValue) reached its \(budget)-symbol cap."
        case .resultTooLarge(let limit, let detail):
            return "Result exceeds the \(limit) limit. \(detail)"
        case .executionLimitExceeded(let limit, let detail):
            return "Execution limit \(limit) exceeded. \(detail)"
        case .unknownResource(let id):
            return "Resource \(id) is unknown to this runtime."
        case .malformedRequest(let detail):
            return "Malformed request: \(detail)"
        }
    }

    /// The corrective payload of §13.3.
    public var jsonValue: RMATPValue {
        var object = RMATPObject()
        object["code"] = .string(code)
        if let message = errorDescription { object["message"] = .string(message) }

        switch self {
        case .unknownAddress(let requested, _, let nearby):
            object["requested"] = .integer(Int64(requested))
            if !nearby.isEmpty {
                object["nearbyFields"] = .array(nearby.map(\.jsonValue))
            }
        case .addressRetired(let address, let path):
            object["address"] = .integer(Int64(address))
            object["path"] = .string(path)
        case .fieldUnavailable(let address, let path, let nullable):
            object["address"] = .integer(Int64(address))
            object["path"] = .string(path)
            object["availability"] = .string("absentInCurrentResource")
            object["nullable"] = .bool(nullable)
            object["suggestedOperation"] = .string("coalesce")
            object["alternatives"] = .array([
                .object(RMATPObject([("field", .string("onUnavailable")), ("value", .string("null"))]))
            ])
        case .addressOutsideCollection(let requested, let requestedCollection, let actualCollection, let path, let validFields):
            object["requested"] = .integer(Int64(requested))
            if let requestedCollection { object["requestedCollection"] = .integer(Int64(requestedCollection)) }
            if let actualCollection { object["actualCollection"] = .integer(Int64(actualCollection)) }
            object["path"] = .string(path)
            object["validFieldsInRequestedCollection"] = .array(validFields.map { .integer(Int64($0)) })
        case .unknownCollection(let address, let available):
            object["requested"] = .integer(Int64(address))
            object["availableCollections"] = .array(available.map(\.jsonValue))
        case .unknownDerivedField(let id, let defined):
            object["requested"] = .string(id)
            object["definedDerivedFields"] = .array(defined.map { .string($0) })
        case .unsupportedPredicate(let operation, let address, let supported),
             .unsupportedFormat(let operation, let address, let supported),
             .unsupportedUnit(let operation, let address, let supported):
            object["requested"] = .string(operation)
            if let address { object["address"] = .integer(Int64(address)) }
            object["supported"] = .array(supported.map { .string($0) })
        case .unsupportedSelector(let form, let supported),
             .unsupportedOperation(let form, let supported):
            object["requested"] = .string(form)
            object["supported"] = .array(supported.map { .string($0) })
        case .typeMismatch(let address, let expected, let received, _):
            if let address { object["address"] = .integer(Int64(address)) }
            object["expected"] = .array(expected.map { .string($0) })
            object["received"] = .string(received)
        case .aliasCollision(let alias):
            object["alias"] = .string(alias)
        case .schemaRevisionUnknown(let namespace, let revision, let current):
            object["namespace"] = .string(namespace)
            if let revision { object["requestedRevision"] = .integer(Int64(revision)) }
            if let current { object["currentRevision"] = .integer(Int64(current)) }
        case .symbolBudgetExceeded(let namespace, let budget):
            object["namespace"] = .string(namespace.rawValue)
            object["budget"] = .integer(Int64(budget))
        case .resultTooLarge(let limit, _):
            object["limit"] = .integer(Int64(limit))
        case .executionLimitExceeded(let limit, _):
            object["limit"] = .string(limit)
        case .unknownResource(let id):
            object["resource"] = .string(id)
        case .malformedRequest:
            break
        }
        return .object(object)
    }
}

/// An address paired with the path it denotes — what `nearbyFields` and
/// `availableCollections` are made of. §16 keeps sensitive fields out of these
/// lists, since they would otherwise leak column names from a hidden region of
/// a schema.
public struct FieldReference: Sendable, Hashable {
    public let address: Address
    public let path: String
    public let name: String

    init(_ symbol: FieldSymbol) {
        self.address = symbol.address
        self.path = symbol.canonicalPath.description
        self.name = symbol.displayName
    }

    var jsonValue: RMATPValue {
        .object(RMATPObject([
            ("address", .integer(Int64(address))),
            ("path", .string(path)),
        ]))
    }
}

/// §13.4 requires validation to complete before execution and to report in a
/// fixed order, and RECOMMENDS returning every validation error at once — a
/// small model repairs a list as cheaply as a single item.
public struct RMATPValidationFailure: LocalizedError, Sendable {
    public let errors: [RMATPError]

    public var errorDescription: String? {
        errors.compactMap(\.errorDescription).joined(separator: " ")
    }

    var jsonValue: RMATPValue {
        if errors.count == 1 { return .object(RMATPObject([("error", errors[0].jsonValue)])) }
        return .object(RMATPObject([("errors", .array(errors.map(\.jsonValue)))]))
    }
}
