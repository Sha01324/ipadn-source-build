import Foundation
import XCTest
@testable import iPadn

final class TFPublicDirectoryTests: XCTestCase {
    private func component(_ cards: String, keys: [Int] = [123], status: String = "open", identity: String = "status-root") -> String {
        let snapshot: [String: Any] = [
            "data": ["apps": [NSNull(), ["keys": keys, "s": "elcln", "modelClass": "App\\Models\\App"]], "status": status],
            "memo": ["id": identity, "name": "status", "path": "apps"]
        ]
        let json = String(data: try! JSONSerialization.data(withJSONObject: snapshot), encoding: .utf8)!
            .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
        return "<div wire:snapshot=\"\(json)\" wire:id=\"\(identity)\">\(cards)</div>"
    }
    private func page(_ cards: String, keys: [Int] = [123], status: String = "open") -> Data {
        Data(component(cards, keys: keys, status: status).utf8)
    }
    private func card(_ id: String, name: String = "Example &amp; Beta") -> String {
        "<a href=\"https://departures.to/apps/\(id)\"><h3>\(name)<span>· 5m ago</span></h3><p>Test &lt;details&gt;.</p></a>"
    }

    func testObservedCardStructureProducesPlainNativeRows() throws {
        let entries = try TFPublicDirectory.parse(page(card("123")))
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].id, "123")
        XCTAssertEqual(entries[0].name, "Example & Beta")
        XCTAssertEqual(entries[0].summary, "Test <details>.")
        XCTAssertEqual(entries[0].url.absoluteString, "https://departures.to/apps/123")
    }

    func testDuplicatesAndOffsiteCardsAreNotAdded() throws {
        let offsite = "<a href=\"https://evil.example/apps/456\"><h3>Wrong host</h3></a>"
        let entries = try TFPublicDirectory.parse(page(card("123") + card("123") + offsite + card("456", name: "Second"), keys: [123, 456]))
        XCTAssertEqual(entries.map(\.id), ["123", "456"])
    }

    func testClosedAndFullSnapshotsCannotBeShownAsOpen() {
        for status in ["closed", "full", "unknown"] {
            XCTAssertThrowsError(try TFPublicDirectory.parse(page(card("123"), status: status)))
        }
    }

    func testMissingStructureAndEmptyPageAreErrorsNotEmptySuccess() {
        XCTAssertThrowsError(try TFPublicDirectory.parse(Data("<h1>Service unavailable</h1>".utf8)))
        XCTAssertThrowsError(try TFPublicDirectory.parse(page("")))
        XCTAssertThrowsError(try TFPublicDirectory.parse(page("<a href=\"https://departures.to/apps/1\">No heading</a>")))
    }

    func testOversizedAndInvalidUTF8AreRejected() {
        XCTAssertThrowsError(try TFPublicDirectory.parse(Data(repeating: 65, count: TFPublicDirectory.maximumBytes + 1)))
        XCTAssertThrowsError(try TFPublicDirectory.parse(Data([0xff, 0xfe])))
    }

    func testHiddenCardsAndHiddenSnapshotsCannotBecomeRows() {
        let value = card("123")
        let hidden = ["<!--\(value)-->", "<script type='text/plain'>\(value)</script>",
                      "<style>\(value)</style>", "<template>\(value)</template>", "<noscript>\(value)</noscript>",
                      "<div hidden>\(value)</div>", "<div aria-hidden='true'>\(value)</div>",
                      "<div class='hidden'>\(value)</div>", "<div style='display: none !important'>\(value)</div>"]
        for cards in hidden { XCTAssertThrowsError(try TFPublicDirectory.parse(page(cards))) }
        for wrapper in ["<!--%@-->", "<script>%@</script>", "<template>%@</template>", "<div hidden>%@</div>"] {
            let html = wrapper.replacingOccurrences(of: "%@", with: component(value))
            XCTAssertThrowsError(try TFPublicDirectory.parse(Data(html.utf8)))
        }
    }

    func testEmptyOpenCannotBorrowOtherComponentsOrOutsideCards() throws {
        let empty = component("", keys: [])
        let closed = component(card("123"), status: "closed", identity: "closed-root")
        XCTAssertEqual(try TFPublicDirectory.parse(Data((empty + closed + card("123")).utf8)), [])
        // The old false-positive reproducer's undeclared card must not manufacture a row.
        XCTAssertEqual(try TFPublicDirectory.parse(page("<!--\(card("123"))-->", keys: [])), [])
        XCTAssertThrowsError(try TFPublicDirectory.parse(page(closed)))
        XCTAssertThrowsError(try TFPublicDirectory.parse(Data((component("") + card("123")).utf8)))
        XCTAssertThrowsError(try TFPublicDirectory.parse(page(card("456"))))
    }

    func testSnapshotIdentityKeysAndAmbiguousComponentsFailClosed() {
        let wrongIdentity = component(card("123")).replacingOccurrences(of: "wire:id=\"status-root\"", with: "wire:id=\"other\"")
        XCTAssertThrowsError(try TFPublicDirectory.parse(Data(wrongIdentity.utf8)))
        XCTAssertThrowsError(try TFPublicDirectory.parse(page(card("123"), keys: [123, 123])))
        let two = component(card("123")) + component(card("456"), keys: [456], identity: "second")
        XCTAssertThrowsError(try TFPublicDirectory.parse(Data(two.utf8)))
    }

    func testDOMHandlesQuotedAnglesAndEntitiesWithoutIncludingHiddenText() throws {
        let html = "<a title='1 > 0' href='https://departures.to/apps/123'><h3>A &#x26; B<span>time</span><script>wrong</script></h3><p>Visible <i hidden>wrong</i>&#9733;</p></a>"
        let rows = try TFPublicDirectory.parse(page(html))
        XCTAssertEqual(rows[0].name, "A & B")
        XCTAssertEqual(rows[0].summary, "Visible ★")
    }

    func testIconTimeAndEmojiCategoriesAreVisibleWithoutOpeningWeb() throws {
        let input = """
        <a href="https://departures.to/apps/123">
          <img src="https://img.departures.to/appicons/abc.png">
          <h3>Plex<span>· 1h ago</span><span hidden>wrong time</span></h3>
          <span class="inline-flex bg-base-200"><span>🍿</span> Entertainment</span>
          <span class="inline-flex bg-base-200"><span>🎳</span> Games</span>
          <span hidden class="inline-flex bg-base-200">Wrong category</span>
          <p hidden>Wrong description</p>
        </a>
        """
        let entry = try XCTUnwrap(TFPublicDirectory.parse(page(input)).first)
        XCTAssertEqual(entry.name, "Plex")
        XCTAssertEqual(entry.iconURL?.absoluteString, "https://img.departures.to/appicons/abc.png")
        XCTAssertEqual(entry.relativeTime, "1h ago")
        XCTAssertEqual(entry.categories, ["🍿 Entertainment", "🎳 Games"])
        XCTAssertNil(entry.summary)
    }

    func testUntrustedIconURLsAreDiscardedAndMissingMetadataStaysOptional() throws {
        let sources = [
            "https://evil.example/appicons/a.png", "http://img.departures.to/appicons/a.png",
            "https://img.departures.to.evil.example/appicons/a.png", "https://img.departures.to/other/a.png",
            "https://img.departures.to@evil.example/appicons/a.png", "data:image/png;base64,AAAA",
            "//img.departures.to/appicons/a.png", "https://img.departures.to:444/appicons/a.png",
            "https://user@img.departures.to/appicons/a.png", "https://img.departures.to/appicons/%2e%2e/private"
        ]
        for source in sources {
            let input = "<a href='https://departures.to/apps/123'><img src='\(source)'><h3>Fallback</h3></a>"
            let entry = try XCTUnwrap(TFPublicDirectory.parse(page(input)).first)
            XCTAssertNil(entry.iconURL, source)
            XCTAssertNil(entry.relativeTime)
            XCTAssertNil(entry.summary)
            XCTAssertEqual(entry.categories, [])
        }
    }

    func testHiddenAndNestedLivewireMetadataCannotLeakIntoCard() throws {
        let input = """
        <a href="https://departures.to/apps/123">
          <div hidden><img src="https://img.departures.to/appicons/hidden.png"></div>
          <div wire:snapshot="other"><img src="https://img.departures.to/appicons/nested.png">
            <span class="inline-flex bg-base-200">Wrong category</span></div>
          <h3>Visible<span style="display:none">· hidden</span><span>· 5m ago</span></h3>
          <img src="https://evil.example/appicons/a.png"><p>Good <i hidden>wrong</i> description</p>
          <span class="inline-flex bg-base-200"><span>🍿</span> Entertainment<i hidden>wrong</i></span>
        </a>
        """
        let entry = try XCTUnwrap(TFPublicDirectory.parse(page(input)).first)
        XCTAssertNil(entry.iconURL)
        XCTAssertEqual(entry.relativeTime, "5m ago")
        XCTAssertEqual(entry.categories, ["🍿 Entertainment"])
        XCTAssertEqual(entry.summary, "Good description")
    }

    func testMissingExpectedIDThrowsDirectoryErrorInsteadOfEmptyResult() {
        let input = "<a><h3>Missing id</h3></a>"
        do {
            _ = try TFPublicDirectory.parse(page(input))
            XCTFail("Missing expected card id must fail closed")
        } catch TFPublicDirectory.DirectoryError.invalidResponse {
            // Expected parser failure, not a successful empty directory.
        } catch {
            XCTFail("Expected DirectoryError.invalidResponse, got \(error)")
        }
    }

    func testDetailDescriptionExcludesRelatedHiddenAndLivewireContent() throws {
        let input = """
        <main>
          <p hidden class="whitespace-pre-wrap">Hidden</p>
          <div wire:snapshot="other"><p class="whitespace-pre-wrap">Nested</p></div>
          <a href="/apps/456"><p class="whitespace-pre-wrap">Related</p></a>
          <p class="whitespace-pre-wrap text-base-content">Visible &amp; useful <i hidden>wrong</i> description.</p>
        </main>
        """
        XCTAssertEqual(try TFPublicDirectory.parseDescription(Data(input.utf8)), "Visible & useful description.")
        XCTAssertNil(try TFPublicDirectory.parseDescription(Data("<main><p>Status</p></main>".utf8)))
        XCTAssertThrowsError(try TFPublicDirectory.parseDescription(Data("<h1>Error</h1>".utf8)))
        XCTAssertThrowsError(try TFPublicDirectory.parseDescription(Data(repeating: 65, count: TFPublicDirectory.maximumBytes + 1)))
        let long = "<main><p class='whitespace-pre-wrap'>\(String(repeating: "x", count: 13000))</p></main>"
        XCTAssertEqual(try TFPublicDirectory.parseDescription(Data(long.utf8))?.count, 12000)
    }

    func testNativeSummaryAndItemCountAreBounded() throws {
        let summary = String(repeating: "x", count: 1000)
        let input = (1...150).map { id in
            "<a href=\"https://departures.to/apps/\(id)\"><h3>App \(id)</h3><p>\(summary)</p></a>"
        }.joined()
        let entries = try TFPublicDirectory.parse(page(input, keys: Array(1...150)))
        XCTAssertEqual(entries.count, 100)
        XCTAssertEqual(entries[0].summary?.count, 240)
    }
}
