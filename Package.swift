// swift-tools-version: 6.0
// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import PackageDescription

let package = Package(
    name: "WebResearch",
    platforms: [.iOS(.v17), .macOS(.v14), .visionOS(.v1)],
    products: [
        .library(name: "WebResearch", targets: ["WebResearch"]),
        .library(name: "BrowserKit", targets: ["BrowserKit"]),
        .library(name: "FullTextRSS", targets: ["FullTextRSS"]),
        .library(name: "HTMLDOM", targets: ["HTMLDOM"]),
        .library(name: "Readability", targets: ["Readability"]),
        .library(name: "SiteConfigData", targets: ["SiteConfigData"]),
        .library(name: "JSToSwiftKit", targets: ["JSToSwiftKit"]),
        .executable(name: "bkfetch", targets: ["bkfetch"]),
        .executable(name: "bkeval", targets: ["bkeval"]),
        .executable(name: "rssparse", targets: ["rssparse"]),
        .executable(name: "jstoswift", targets: ["jstoswift"]),
    ],
    dependencies: [
        .package(url: "https://github.com/scinfu/SwiftSoup.git", from: "2.13.5"),
    ],
    targets: [
        .target(name: "WebResearch", dependencies: ["BrowserKit", "FullTextRSS", "SiteConfigData"]),
        .target(name: "BrowserKit", dependencies: ["SwiftSoup", "FullTextRSS", "SiteConfigData", "JSToSwiftKit"], exclude: ["RMATP/README.md"]),
        .systemLibrary(name: "CLibXML2", providers: [.brew(["libxml2"]), .apt(["libxml2-dev"])]),
        .target(name: "HTMLDOM", dependencies: ["CLibXML2"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "Readability", dependencies: ["HTMLDOM"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "FullTextRSS", dependencies: ["HTMLDOM", "Readability"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "SiteConfigData", resources: [.copy("site-config")]),
        .target(name: "JSToSwiftKit", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "bkfetch", dependencies: ["BrowserKit"]),
        .executableTarget(name: "bkeval", dependencies: ["BrowserKit", "SiteConfigData"]),
        .executableTarget(name: "rssparse", dependencies: ["FullTextRSS", "SiteConfigData"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "jstoswift", dependencies: ["JSToSwiftKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "WebResearchTests", dependencies: ["WebResearch"]),
        .testTarget(name: "BrowserKitTests", dependencies: ["BrowserKit", "FullTextRSS", "SiteConfigData"], resources: [.copy("Cassettes"), .copy("Fixtures")]),
        .testTarget(name: "RSSParseTests", dependencies: ["HTMLDOM", "Readability", "FullTextRSS"], resources: [.copy("Fixtures")], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "JSToSwiftKitTests", dependencies: ["JSToSwiftKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
