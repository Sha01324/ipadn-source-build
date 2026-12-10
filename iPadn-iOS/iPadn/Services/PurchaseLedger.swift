import Foundation
import CoreFoundation

/// Ledger details; RAP JSON import stays separate from the active AppleService account.
struct PurchaseLedgerLine: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let date: String?
    let amount: String?
    let kind: String?
    let mediaType: String?
    let subscription: String?
    let isFree: Bool?
    let isCredit: Bool?
    /// Only a source-verified parent App Store ID, never itemId or a name match.
    /// Current Commerce/RAP evidence does not establish a parent field, so parsers leave this nil.
    var parentAppID: String? = nil
}

struct PurchaseLedgerInvoice: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let order: String?
    let date: String?
    let amount: String?
    let pending: Bool?
    var lines: [PurchaseLedgerLine]
}

struct PurchaseLedgerBatch {
    let invoices: [PurchaseLedgerInvoice]
    let nextCursor: String
}

enum PurchaseLedgerError: Error, LocalizedError {
    case invalid, limit, repeated, ended
    var errorDescription: String? {
        switch self {
        case .invalid: return "账单格式不受支持或关键字段缺失。未保存原始响应。"
        case .limit: return "账单达到安全处理上限，记录不完整。"
        case .repeated: return "分页游标重复或账单行冲突，已停止；记录不完整。"
        case .ended: return "此次分页已结束，请重新开始同步。"
        }
    }
}

enum PurchaseLedgerParser {
    static let maxBytes = 8 * 1024 * 1024
    static func parse(_ data: Data) throws -> PurchaseLedgerBatch {
        guard data.count <= maxBytes else { throw PurchaseLedgerError.limit }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let purchases = root["purchases"] as? [[String: Any]],
              let next = root["nextBatchId"] as? String, next.utf8.count <= 4096 else {
            throw PurchaseLedgerError.invalid
        }
        guard purchases.count <= 1000 else { throw PurchaseLedgerError.limit }
        let invoices = try purchases.map { purchase -> PurchaseLedgerInvoice in
            let id = try required(purchase, "purchaseId")
            guard let items = purchase["plis"] as? [[String: Any]], items.count <= 5000 else {
                throw PurchaseLedgerError.invalid
            }
            var ids = Set<String>()
            let lines = try items.map { item -> PurchaseLedgerLine in
                let lineID = try required(item, "itemId")
                guard ids.insert(lineID).inserted else { throw PurchaseLedgerError.repeated }
                if let parent = try text(item, "purchaseId"), parent != id { throw PurchaseLedgerError.invalid }
                guard let localized = item["localizedContent"] as? [String: Any] else { throw PurchaseLedgerError.invalid }
                let name = try text(localized, "nameForDisplay") ?? text(item, "title")
                guard let name, !name.isEmpty else { throw PurchaseLedgerError.invalid }
                var subscription = try text(localized, "subscriptionCoverageDescription")
                if let value = item["subscriptionInfo"], !(value is NSNull) {
                    if let string = value as? String {
                        guard string.utf8.count <= 4096 else { throw PurchaseLedgerError.limit }
                        if !string.isEmpty { subscription = string }
                    } else if let dictionary = value as? [String: Any] {
                        // Never retain arbitrary account/payment fields nested in an unknown object.
                        subscription = try text(dictionary, "subscriptionType") ?? subscription
                    } else if !(value is [Any]) { throw PurchaseLedgerError.invalid }
                }
                return PurchaseLedgerLine(id: lineID, name: name, date: try text(item, "pliDate"),
                    amount: try text(item, "amountPaid"), kind: try text(item, "lineItemType"),
                    mediaType: try text(localized, "mediaType"), subscription: subscription,
                    isFree: try boolean(item, "isFreePurchase"), isCredit: try boolean(item, "isCredit"))
            }
            return PurchaseLedgerInvoice(id: id, order: try text(purchase, "weborder"),
                date: try text(purchase, "invoiceDate") ?? text(purchase, "purchaseDate"),
                amount: try text(purchase, "invoiceAmount"), pending: try boolean(purchase, "isPendingPurchase"), lines: lines)
        }
        guard Set(invoices.map(\.id)).count == invoices.count else { throw PurchaseLedgerError.repeated }
        return PurchaseLedgerBatch(invoices: invoices, nextCursor: next)
    }
    private static func required(_ object: [String: Any], _ key: String) throws -> String {
        guard let value = try text(object, key), !value.isEmpty else { throw PurchaseLedgerError.invalid }
        return value
    }
    private static func text(_ object: [String: Any], _ key: String) throws -> String? {
        guard let value = object[key], !(value is NSNull) else { return nil }
        guard let string = value as? String else { throw PurchaseLedgerError.invalid }
        guard string.utf8.count <= 4096 else { throw PurchaseLedgerError.limit }
        return string.isEmpty ? nil : string
    }
    private static func boolean(_ object: [String: Any], _ key: String) throws -> Bool? {
        guard let value = object[key], !(value is NSNull) else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw PurchaseLedgerError.invalid }
        return number.boolValue
    }
}

/// Transactional accumulation: a rejected page cannot mutate earlier accepted pages.
struct PurchaseLedgerAccumulator {
    private(set) var invoices: [PurchaseLedgerInvoice] = []
    private(set) var pageCount = 0
    private(set) var reachedEnd = false
    private var cursors = Set<String>()
    mutating func ingest(_ batch: PurchaseLedgerBatch) throws {
        guard !reachedEnd else { throw PurchaseLedgerError.ended }
        guard pageCount < 1000 else { throw PurchaseLedgerError.limit }
        if !batch.nextCursor.isEmpty, cursors.contains(batch.nextCursor) { throw PurchaseLedgerError.repeated }
        var merged = invoices
        for invoice in batch.invoices {
            if let index = merged.firstIndex(where: { $0.id == invoice.id }) {
                var existing = merged[index]
                guard existing.order == invoice.order, existing.date == invoice.date,
                      existing.amount == invoice.amount, existing.pending == invoice.pending else { throw PurchaseLedgerError.repeated }
                for line in invoice.lines {
                    if let old = existing.lines.first(where: { $0.id == line.id }) {
                        guard old == line else { throw PurchaseLedgerError.repeated }
                    } else { existing.lines.append(line) }
                }
                merged[index] = existing
            } else { merged.append(invoice) }
        }
        guard merged.count <= 20000, merged.reduce(0, { $0 + $1.lines.count }) <= 50000 else { throw PurchaseLedgerError.limit }
        invoices = merged; pageCount += 1
        if !batch.nextCursor.isEmpty { cursors.insert(batch.nextCursor) }
        reachedEnd = batch.nextCursor.isEmpty
    }
}

enum PurchaseLedgerCSV {
    static func cell(_ value: String) -> String {
        // Formula protection precedes RFC4180 escaping. Inspect leading whitespace/control characters.
        let probe = value.drop(while: { $0.isWhitespace || $0.unicodeScalars.allSatisfy { $0.value < 32 } })
        let safe = probe.first.map { "=+-@".contains($0) } == true ? "'" + value : value
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    static func make(_ invoices: [PurchaseLedgerInvoice], source: String) -> Data {
        var rows = [["来源（用户确认）", "订单号", "发票日期", "订单总额原文（勿逐行求和）", "待处理", "行标识", "名称", "行日期", "行金额原文", "类型", "媒体类型", "订阅历史描述（非当前权益）", "免费", "Credit"]]
        func flag(_ value: Bool?) -> String { value.map { $0 ? "是" : "否" } ?? "未知" }
        for invoice in invoices {
            if invoice.lines.isEmpty {
                // An accepted invoice must not disappear just because no line details are available.
                rows.append([source, invoice.order ?? invoice.id, invoice.date ?? "", invoice.amount ?? "", flag(invoice.pending), "", "", "", "", "", "", "", "未知", "未知"])
            }
            for line in invoice.lines {
                rows.append([source, invoice.order ?? invoice.id, invoice.date ?? "", invoice.amount ?? "", flag(invoice.pending), line.id, line.name, line.date ?? "", line.amount ?? "", line.kind ?? "", line.mediaType ?? "", line.subscription ?? "", flag(line.isFree), flag(line.isCredit)])
            }
        }
        return Data(("\u{FEFF}" + rows.map { $0.map(cell).joined(separator: ",") }.joined(separator: "\r\n")).utf8)
    }
}
