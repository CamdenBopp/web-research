import XCTest
import WebResearch

final class PackageIntegrationTests: XCTestCase {
    func testUnifiedImportExposesSearchAndExtraction() {
        XCTAssertTrue(BrowserSearch.Engine.allCases.contains(.web))
        XCTAssertTrue(BrowserSearch.Engine.allCases.contains(.academic))
        let options = FTROptions()
        _ = FullTextFeedGenerator(options: options)
        _ = PageFetch.self
        _ = OllamaWebSearchService.self
    }
}
