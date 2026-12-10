import XCTest
@testable import iPadn

final class PurchaseLedgerTests: XCTestCase {
    private func fixture(_ next: String = "", purchase: String = "order-1", item: String = "line-1", name: String = "Monthly", amount: Any = "$9.99", extra: [String: Any] = [:]) throws -> Data {
        var line: [String: Any] = ["itemId": item, "purchaseId": purchase, "amountPaid": amount, "lineItemType": "SUBSCRIPTION", "isFreePurchase": false, "isCredit": true, "localizedContent": ["nameForDisplay": name, "mediaType": "Subscription"], "subscriptionInfo": ["subscriptionType": "Monthly", "paymentMethod": "DO NOT RETAIN"]]
        extra.forEach { line[$0.key] = $0.value }
        return try JSONSerialization.data(withJSONObject: ["nextBatchId": next, "purchases": [["purchaseId": purchase, "weborder": "WEB-1", "invoiceAmount": "$9.99", "plis": [line], "dsid": "DO NOT RETAIN", "billingName": "DO NOT RETAIN"]]])
    }
    func testRenewalsRemainSeparateAndOnlyTerminalCursorEnds() throws {
        var value = PurchaseLedgerAccumulator()
        try value.ingest(PurchaseLedgerParser.parse(fixture("cursor-1")))
        XCTAssertFalse(value.reachedEnd)
        try value.ingest(PurchaseLedgerParser.parse(fixture("", purchase: "order-2", item: "line-1")))
        XCTAssertEqual(value.invoices.count, 2)
        XCTAssertTrue(value.reachedEnd)
        XCTAssertEqual(value.invoices[0].lines[0].subscription, "Monthly")
        XCTAssertEqual(value.invoices[0].lines[0].isCredit, true)
    }
    func testRepeatedCursorRejectedTransactionally() throws {
        var value = PurchaseLedgerAccumulator()
        try value.ingest(PurchaseLedgerParser.parse(fixture("same")))
        XCTAssertThrowsError(try value.ingest(PurchaseLedgerParser.parse(fixture("same", purchase: "new"))))
        XCTAssertEqual(value.invoices.count, 1)
        XCTAssertEqual(value.pageCount, 1)
        XCTAssertFalse(value.reachedEnd)
    }
    func testConflictingLineRejectedWithoutLosingEarlierPage() throws {
        var value = PurchaseLedgerAccumulator()
        try value.ingest(PurchaseLedgerParser.parse(fixture("first")))
        XCTAssertThrowsError(try value.ingest(PurchaseLedgerParser.parse(fixture("", name: "Changed"))))
        XCTAssertEqual(value.invoices[0].lines[0].name, "Monthly")
        XCTAssertFalse(value.reachedEnd)
    }
    func testStrictEnvelopeAndBooleanTypes() throws {
        for invalid in ["{}", "{\"purchases\":[]}", "{\"nextBatchId\":null,\"purchases\":[]}", "{\"nextBatchId\":\"\",\"purchases\":{}}"] {
            XCTAssertThrowsError(try PurchaseLedgerParser.parse(Data(invalid.utf8)))
        }
        XCTAssertThrowsError(try PurchaseLedgerParser.parse(fixture(extra: ["isCredit": 1])))
        XCTAssertThrowsError(try PurchaseLedgerParser.parse(fixture(amount: 9.99)))
        XCTAssertThrowsError(try PurchaseLedgerParser.parse(fixture(extra: ["purchaseId": "other"])))
    }
    func testMissingAmountIsUnknownAndSecretsNotEncoded() throws {
        let batch = try PurchaseLedgerParser.parse(fixture(amount: NSNull()))
        XCTAssertNil(batch.invoices[0].lines[0].amount)
        let encoded = String(decoding: try JSONEncoder().encode(batch.invoices), as: UTF8.self)
        XCTAssertFalse(encoded.contains("DO NOT RETAIN"))
        XCTAssertFalse(encoded.contains("dsid"))
        XCTAssertFalse(encoded.contains("paymentMethod"))
    }
    func testCSVFormulaProtectionAndEscaping() throws {
        XCTAssertEqual(PurchaseLedgerCSV.cell(" \t=SUM(A1)"), "\"' \t=SUM(A1)\"")
        XCTAssertEqual(PurchaseLedgerCSV.cell("a,\"b\"\n"), "\"a,\"\"b\"\"\n\"")
        XCTAssertEqual(PurchaseLedgerCSV.cell("@x"), "\"'@x\"")
        let csv = PurchaseLedgerCSV.make(try PurchaseLedgerParser.parse(fixture()).invoices, source: "=bad")
        XCTAssertTrue(String(decoding: csv, as: UTF8.self).contains("\"'=bad\""))
    }
    func testEmptyInvoiceSurvivesCSVExport() throws {
        let data = Data(#"{"nextBatchId":"","purchases":[{"purchaseId":"EMPTY-ORDER","weborder":"WEB-EMPTY","invoiceAmount":"$9.99","plis":[]}]}"#.utf8)
        var value = PurchaseLedgerAccumulator()
        try value.ingest(PurchaseLedgerParser.parse(data))
        XCTAssertEqual(value.invoices.count, 1)
        XCTAssertTrue(value.invoices[0].lines.isEmpty)
        let csv = String(decoding: PurchaseLedgerCSV.make(value.invoices, source: "=source"), as: UTF8.self)
        XCTAssertTrue(csv.contains("WEB-EMPTY"))
        XCTAssertTrue(csv.contains("$9.99"))
        XCTAssertTrue(csv.contains("'=source"))
        XCTAssertEqual(csv.components(separatedBy: "\r\n").count, 2)
    }
    func testLimitsAndEndedAccumulator() throws {
        XCTAssertThrowsError(try PurchaseLedgerParser.parse(Data(repeating: 32, count: PurchaseLedgerParser.maxBytes + 1)))
        XCTAssertThrowsError(try PurchaseLedgerParser.parse(fixture(name: String(repeating: "x", count: 4097))))
        var value = PurchaseLedgerAccumulator()
        let end = try PurchaseLedgerParser.parse(fixture())
        try value.ingest(end)
        XCTAssertThrowsError(try value.ingest(end))
    }

    func testCommercePageRequiresCompletionAndPreservesRenewalLines() throws {
        func payload(_ complete: Any? = false, _ item: String = "iap-1", _ kind: String = "Subscription") throws -> Data {
            var attrs: [String: Any] = ["purchases": [["order-id": "ORD-1", "invoice-date": "2025-01-02", "items": [["item-id": item, "item-name": "Monthly plan", "kind": kind, "purchase-date": "2025-01-02", "amountPaid": "$4.99"]]]]]
            if let complete { attrs["is-complete"] = complete }
            return try JSONSerialization.data(withJSONObject: ["data": ["attributes": attrs]])
        }
        var seen = Set<String>()
        let first = try CommercePurchaseHistory.parsePage(payload(), seenOrderIDs: &seen, requireCompletionFlag: true)
        XCTAssertFalse(first.isComplete)
        XCTAssertNil(first.ledgerInvoices[0].lines[0].amount)
        let repeatedOrder = try CommercePurchaseHistory.parsePage(payload(false, "iap-2", "IAP"), seenOrderIDs: &seen, requireCompletionFlag: true)
        XCTAssertEqual(repeatedOrder.newInvoiceCount, 0)
        XCTAssertEqual(repeatedOrder.ledgerInvoices[0].lines[0].id, "ORD-1:iap-2")
        let merged = CommercePurchaseHistory.mergeLedgerInvoices(first.ledgerInvoices + repeatedOrder.ledgerInvoices)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].lines.map(\.id), ["ORD-1:iap-1", "ORD-1:iap-2"])
        XCTAssertThrowsError(try CommercePurchaseHistory.parsePage(payload(nil), seenOrderIDs: &seen, requireCompletionFlag: true))
        XCTAssertThrowsError(try CommercePurchaseHistory.parsePage(payload("false"), seenOrderIDs: &seen, requireCompletionFlag: true))
    }

    func testCommerceExcludesAppKindsAndKeepsNonAppOnlyLedgerKinds() throws {
        let payload = #"{"data":{"attributes":{"is-complete":true,"purchases":[{"order-id":"O","items":[{"item-id":"123","item-name":"App","kind":"iOS App"},{"item-id":"a","item-name":"IAP","kind":"in-app purchase"},{"item-id":"b","item-name":"Unknown","kind":"Book"}]}]}}}"#
        var seen = Set<String>()
        let result = try CommercePurchaseHistory.parsePage(Data(payload.utf8), seenOrderIDs: &seen, requireCompletionFlag: true)
        XCTAssertEqual(result.apps.map(\.id), ["123"])
        XCTAssertEqual(result.ledgerInvoices.flatMap(\.lines).map(\.id), ["O:a"])
        XCTAssertEqual(result.ledgerInvoices[0].lines[0].name, "IAP")
    }

    func testCommerceMergeDoesNotRepeatTheSameConflictingLineOnRetry() {
        func invoice(_ name: String) -> PurchaseLedgerInvoice {
            PurchaseLedgerInvoice(id: "ORDER", order: "ORDER", date: nil, amount: nil, pending: nil,
                lines: [PurchaseLedgerLine(id: "ORDER:line", name: name, date: nil, amount: nil, kind: "Subscription",
                    mediaType: nil, subscription: nil, isFree: nil, isCredit: nil)])
        }
        let merged = CommercePurchaseHistory.mergeLedgerInvoices([invoice("first"), invoice("second"), invoice("second")])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].lines.map(\.name), ["first", "second"])
        XCTAssertEqual(merged[0].lines.map(\.id), ["ORDER:line", "ORDER:line#2"])
    }
}

extension PurchaseLedgerTests {
    private func exportLine(_ id: String = "line", name: String = "Same name", parent: String? = nil,
                            date: String? = nil, amount: String? = nil) -> PurchaseLedgerLine {
        PurchaseLedgerLine(id: id, name: name, date: date, amount: amount, kind: "Subscription",
                           mediaType: nil, subscription: "Historical coverage", isFree: nil, isCredit: nil,
                           parentAppID: parent)
    }
    private func exportInvoice(_ lines: [PurchaseLedgerLine]) -> PurchaseLedgerInvoice {
        PurchaseLedgerInvoice(id: "invoice", order: "ORDER", date: "INVOICE DATE NOT LINE DATE",
                              amount: "$100 NOT LINE AMOUNT", pending: nil, lines: lines)
    }
    private var exportApps: [OwnedApp] {
        [OwnedApp(id: "101", bundleID: "app.one", name: "Same name", version: "1"),
         OwnedApp(id: "202", bundleID: "app.two", name: "Same name", version: "2"),
         OwnedApp(id: "303", bundleID: "app.three", name: "No IAP", version: "3")]
    }
    func testJointExportExactParentOnlyAndAllAppsSurvive() {
        let invoice = exportInvoice([exportLine("exact", parent: "202", date: " 2026年12月10日 ", amount: "¥6.00"),
                                     exportLine("101"), exportLine("orphan", parent: "999"),
                                     exportLine("invalid", parent: " 101")])
        let csv = PurchaseExport.csv(exportApps, listed: ["202": false], downloaded: ["202"],
                                     locale: Locale(identifier: "zh_Hans_CN"), invoices: [invoice, invoice])
        let rows = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }.map { $0.components(separatedBy: ",") }
        XCTAssertEqual(rows.count, 7)
        XCTAssertTrue(rows.allSatisfy { $0.count == 16 })
        XCTAssertEqual(rows[1][1], "101")
        XCTAssertEqual(rows[1][7], "无已关联内购")
        XCTAssertEqual(rows[2][1], "202")
        XCTAssertEqual(rows[2][7], "已关联")
        XCTAssertEqual(rows[2][8], "Same name")
        XCTAssertEqual(rows[2][10], " 2026年12月10日 ")
        XCTAssertEqual(rows[2][11], "¥6.00")
        XCTAssertEqual(rows[2][15], "202")
        XCTAssertEqual(rows[3][1], "303")
        for row in rows.dropFirst(4) {
            XCTAssertTrue(row.prefix(7).allSatisfy { $0.isEmpty })
            XCTAssertEqual(row[7], "未关联")
        }
        XCTAssertEqual(rows[4][14], "101") // itemId == App ID is still not parent evidence.
        XCTAssertFalse(csv.contains("INVOICE DATE NOT LINE DATE"))
        XCTAssertFalse(csv.contains("$100 NOT LINE AMOUNT"))
        XCTAssertEqual(csv, PurchaseExport.csv(exportApps, listed: ["202": false], downloaded: ["202"],
                                               locale: Locale(identifier: "zh_Hans_CN"), invoices: [invoice, invoice]))
    }
    func testJointExportEmptyFieldsAndOldCallingConvention() {
        let old = PurchaseExport.csv(exportApps, listed: [:], downloaded: [], locale: Locale(identifier: "zh_Hans_CN"))
        XCTAssertEqual(old.components(separatedBy: "\r\n").filter { !$0.isEmpty }.count, 4)
        let csv = PurchaseExport.csv([], listed: [:], downloaded: [], invoices: [exportInvoice([exportLine()])])
        let row = csv.components(separatedBy: "\r\n")[1].components(separatedBy: ",")
        XCTAssertTrue(row.prefix(7).allSatisfy { $0.isEmpty })
        XCTAssertEqual(row[10], "")
        XCTAssertEqual(row[11], "")
        XCTAssertEqual(PurchaseExport.csv([], listed: [:], downloaded: []).components(separatedBy: "\r\n").count, 2)
    }
    func testJointExportQuotesNewlinesFormulaAndDate() {
        XCTAssertEqual(PurchaseExport.field(" \t=SUM(A1)"), "' \t=SUM(A1)")
        XCTAssertEqual(PurchaseExport.field("\u{01}@bad"), "'\u{01}@bad")
        XCTAssertEqual(PurchaseExport.field("+1"), "'+1")
        XCTAssertEqual(PurchaseExport.field("-1"), "'-1")
        XCTAssertEqual(PurchaseExport.field("a,\"b\"\r\n"), "\"a,\"\"b\"\"\r\n\"")
        let line = exportLine("row", name: " \t=CMD(\"x\")\n", parent: "101", date: "RAW\n\"DATE\"", amount: "@money")
        var app = exportApps[0]
        app.purchaseDate = Date(timeIntervalSince1970: 1704067200)
        let csv = PurchaseExport.csv([app], listed: [:], downloaded: [], locale: Locale(identifier: "en_US_POSIX"),
                                     invoices: [exportInvoice([line])])
        XCTAssertTrue(csv.contains("01/01/2024"))
        XCTAssertTrue(csv.contains(PurchaseExport.field(line.name)))
        XCTAssertTrue(csv.contains("\"RAW\n\"\"DATE\"\"\""))
        XCTAssertTrue(csv.contains("'@money"))
    }
    func testOldLedgerDecodeAndParentCloneRoundTrip() throws {
        let legacy = Data(#"{"id":"old","name":"Old","date":null,"amount":null,"kind":null,"mediaType":null,"subscription":null,"isFree":null,"isCredit":null}"#.utf8)
        let old = try JSONDecoder().decode(PurchaseLedgerLine.self, from: legacy)
        XCTAssertNil(old.parentAppID)
        let first = exportInvoice([exportLine(parent: "101")])
        let second = exportInvoice([exportLine(parent: "202")])
        let third = exportInvoice([exportLine(parent: "303")])
        let merged = CommercePurchaseHistory.mergeLedgerInvoices([first, second, second, third, third])
        XCTAssertEqual(merged[0].lines.map(\.id), ["line", "line#2", "line#3"])
        XCTAssertEqual(merged[0].lines.map(\.parentAppID), ["101", "202", "303"])
        XCTAssertEqual(try JSONDecoder().decode([PurchaseLedgerInvoice].self, from: JSONEncoder().encode(merged)), merged)
    }
    func testCommerceDoesNotInventParentMoneySubscriptionOrLineDate() throws {
        let payload = #"{"data":{"attributes":{"is-complete":true,"purchases":[{"order-id":"O","invoice-date":"2026-12-10","items":[{"item-id":"101","item-name":"Same name","kind":"IAP","parent-app-id":"101","parentAppId":"101","amountPaid":"$5","subscriptionInfo":"active"},{"item-id":"102","item-name":"Raw date","kind":"Subscription","purchase-date":"  Dec 10, 2026\n"}]}]}}}"#
        var seen = Set<String>()
        let result = try CommercePurchaseHistory.parsePage(Data(payload.utf8), seenOrderIDs: &seen, requireCompletionFlag: true)
        let lines = result.ledgerInvoices[0].lines
        XCTAssertEqual(lines.count, 2)
        XCTAssertNil(lines[0].parentAppID)
        XCTAssertNil(lines[0].date)
        XCTAssertNil(lines[0].amount)
        XCTAssertNil(lines[0].subscription)
        XCTAssertEqual(lines[1].date, "  Dec 10, 2026\n")
        let rap = try PurchaseLedgerParser.parse(fixture(extra: ["parentAppId": "101", "app-id": "101"]))
        XCTAssertNil(rap.invoices[0].lines[0].parentAppID)
    }
}
