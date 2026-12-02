// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

final class WebsiteRegressionTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil,
                                                        subdirectory: "Fixtures/WebsiteRegressions")))
    }
    private func html(_ name: String) throws -> String { String(decoding: try fixture(name), as: UTF8.self) }

    func testArxivHTMLKeepsPaperRatherThanOnlyResultsTable() throws {
        let url = URL(string: "https://arxiv.org/html/1706.03762v7")!
        let document = PageReader.extractHTMLDocument(html: try html("arxiv-attention.html"), url: url)
        XCTAssertEqual(document.extractor, "semantic/latexml")
        XCTAssertTrue(document.body.contains("Introduction"))
        XCTAssertTrue(document.body.contains("Model Architecture"))
        XCTAssertTrue(document.body.contains("Conclusion"))
        XCTAssertTrue(document.body.contains("Transformer (big)"))
        XCTAssertGreaterThan(document.body.count, 20_000)
    }

    func testAllrecipesIncludesIngredientsAndDirectionsInsteadOfOnlyIntro() throws {
        let url = URL(string: "https://www.allrecipes.com/recipe/17303/taco-pie/")!
        let document = PageReader.extractHTMLDocument(html: try html("allrecipes-recipe.html"), url: url)
        XCTAssertEqual(document.extractor, "payload/json-ld/recipe")
        XCTAssertEqual(document.title, "Taco Pie")
        XCTAssertEqual(document.author, "Stephanie")
        XCTAssertTrue(document.body.contains("## Ingredients"))
        XCTAssertTrue(document.body.contains("ground beef"))
        XCTAssertTrue(document.body.contains("350 degrees F"))
        XCTAssertTrue(document.body.contains("## Directions"))
    }

    func testOpaqueFacebookHydrationDataIsNotRecoveredAsArticle() throws {
        let manifest = ":" + (0..<250).map(String.init).joined(separator: ",")
        let mimeTypes = String(repeating: "application/pdf, application/x-pdf, image/*, video/mp4, ", count: 12)
        for key in ["data", "content", "html", "files"] {
            let page = "<script type='application/json'>{\"\(key)\":\"\(manifest)\"}</script>"
            XCTAssertNil(PayloadRecovery.recover(html: page, url: URL(string: "https://www.facebook.com/post")!))
            let mimePage = "<script type='application/json'>{\"\(key)\":\"\(mimeTypes)\"}</script>"
            XCTAssertNil(PayloadRecovery.recover(html: mimePage, url: URL(string: "https://www.facebook.com/post")!))
        }
    }

    func testRecipeInstructionsSupportSectionsAndHTMLText() throws {
        let instructions = #"[{"@type":"HowToSection","itemListElement":[{"@type":"HowToStep","text":"<p>Mix &amp; bake.</p>"}]}]"#
        let page = """
        <script type="application/ld+json">
        {"@type":"Recipe","name":"Test recipe","recipeIngredient":["Flour"],"recipeInstructions":\(instructions)}
        </script>
        """
        let recovered = try XCTUnwrap(PayloadRecovery.recover(html: page, url: URL(string: "https://recipes.example/")!))
        XCTAssertTrue(recovered.bodyText?.contains("1. Mix & bake.") == true)
    }

    func testChallengeResponseThrowsInsteadOfReturningSuccessfulArticle() async throws {
        let url = URL(string: "https://www.drupal.org/node/1327354")!
        let transport = Routes(responses: [url.absoluteString: (url, "text/html", try fixture("drupal-challenge.html"))])
        let session = PageSession(transport: transport)
        do {
            _ = try await session.fetch(url)
            XCTFail("A browser verification page is not a successful article fetch")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("browser verification challenge"))
        }
        XCTAssertFalse(PageReader.isAccessChallenge("<title>JavaScript guide</title><p>Enable JavaScript to run examples.</p>"))
    }

    func testSwiftRedirectRecoversDocCAndReportsDestinationURL() async throws {
        let start = URL(string: "https://www.swift.org/documentation/")!
        let destination = URL(string: "https://docs.swift.org/latest/documentation/")!
        let dataURL = URL(string: "https://docs.swift.org/latest/data/documentation.json")!
        let transport = Routes(responses: [
            start.absoluteString: (start, "text/html", try fixture("swift-redirect.html")),
            destination.absoluteString: (destination, "text/html", try fixture("swift-docc-shell.html")),
            dataURL.absoluteString: (dataURL, "application/json", try fixture("swift-documentation.json")),
        ])
        let result = try await PageSession(transport: transport).fetch(start)
        XCTAssertEqual(result.finalURL, destination)
        XCTAssertTrue(result.text.contains("payload/docc"))
        XCTAssertTrue(result.text.contains("The Swift Programming Language"))
        XCTAssertTrue(result.text.contains("https://docs.swift.org/latest/documentation/the-swift-programming-language"))
        XCTAssertTrue(result.text.contains("Followed the page's redirect stub"))
        XCTAssertFalse(result.text.contains("likely rendered with JavaScript"))
    }

    func testDocCChapterPreservesProseCodeAndSections() throws {
        let url = URL(string: "https://docs.swift.org/latest/documentation/the-swift-programming-language/thebasics/")!
        let document = try XCTUnwrap(DocCRecovery.document(data: try fixture("swift-thebasics.json"), pageURL: url))
        XCTAssertEqual(document.title, "The Basics")
        XCTAssertTrue(document.body.contains("maximumNumberOfLoginAttempts"))
        XCTAssertTrue(document.body.contains("```swift"))
        XCTAssertTrue(document.body.contains("Declaring Constants and Variables"))
        XCTAssertTrue(document.body.contains("Assertions and Preconditions"))
        XCTAssertGreaterThan(document.body.count, 40_000)
    }

    func testDocCDoesNotGuessDataEndpointForUnrelatedApp() {
        XCTAssertNil(DocCRecovery.dataURL(html: "<div id='app'></div>", pageURL: URL(string: "https://example.com/documentation")!))
    }

    func testRustLearningLandingPageIncludesMoreThanFirstBook() throws {
        let url = URL(string: "https://rust-lang.org/learn/")!
        let document = PageReader.extractHTMLDocument(html: try html("rust-learn.html"), url: url)
        XCTAssertEqual(document.extractor, "semantic/main")
        XCTAssertTrue(document.body.contains("Cargo Book"))
        XCTAssertTrue(document.body.contains("Master Rust"))
        XCTAssertTrue(document.body.contains("Read the Book!"))
    }

    func testNPRIndexKeepsMultipleHeadlinesRatherThanOneCaption() throws {
        let url = URL(string: "https://www.npr.org/")!
        let document = PageReader.extractHTMLDocument(html: try html("npr-headlines.html"), url: url)
        XCTAssertEqual(document.kind, "listing")
        XCTAssertEqual(document.extractor, "semantic/headlines")
        XCTAssertTrue(document.body.contains("House sends sweeping permitting bill"))
        XCTAssertTrue(document.body.contains("Legendary investor Warren Buffett"))
        XCTAssertTrue(document.body.contains("https://www.npr.org/2026/"))
        XCTAssertTrue(document.warnings.contains { $0.contains("headline index") })
    }

    private struct Routes: HTTPTransport {
        let responses: [String: (URL, String, Data)]
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            guard let (url, mime, data) = responses[request.url!.absoluteString] else { throw URLError(.resourceUnavailable) }
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": mime])!)
        }
    }
}
