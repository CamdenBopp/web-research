// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
// Derived from Defuddle; upstream MIT notice: LICENSES/Defuddle-MIT.txt
import Foundation

struct DefuddleMetaTagItem {
    var name: String?
    var property: String?
    var content: String
}

struct DefuddleDebugRemoval: Identifiable {
    let id = UUID()
    let step: String
    let selector: String?
    let reason: String?
    let text: String
}

struct DefuddleDebugInfo {
    var contentSelector: String
    var removals: [DefuddleDebugRemoval]
}

struct DefuddleOptions {
    var debug = false
    var markdown = true
    var separateMarkdown = true
    var removeExactSelectors = true
    var removePartialSelectors = true
    var removeImages = false
    var removeHiddenElements = true
    var removeLowScoring = true
    var removeSmallImages = true
    var standardize = true
    var removeContentPatterns = true
    var contentSelector: String?
    var language: String?
    var includeReplies: Bool = true
}

struct DefuddleResponse {
    var title: String
    var description: String
    var domain: String
    var favicon: String
    var image: String
    var language: String
    var parseTime: TimeInterval
    var published: String
    var author: String
    var site: String
    var schemaOrgData: [[String: Any]]
    var wordCount: Int
    var content: String
    var contentMarkdown: String?
    var extractorType: String?
    var metaTags: [DefuddleMetaTagItem]
    var debug: DefuddleDebugInfo?
    var profile: [String: TimeInterval]?
    var variables: [String: String]?
}

struct DefuddleExtraction {
    var extractorType: String
    var contentHTML: String
    var title: String?
    var author: String?
    var published: String?
    var site: String?
    var description: String?
    var image: String?
    var language: String?
    var variables: [String: String] = [:]
}
