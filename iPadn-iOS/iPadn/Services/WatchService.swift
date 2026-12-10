import Foundation

/// A storefront price from the moment it was first seen.
struct PricePoint: Codable, Hashable {
    var date: Date
    var price: Double
}

/// Something about a followed app that changed between two checks.
enum WatchChange: Codable, Hashable {
    case newVersion(String)
    case priceDrop(from: Double, to: Double)
    case free(from: Double)
    case priceRise(from: Double, to: Double)
    case delisted
    case relisted

    /// Higher is more worth showing when one check finds several changes.
    var rank: Int {
        switch self {
        case .free: return 5
        case .priceDrop: return 4
        case .delisted: return 3
        case .newVersion: return 2
        case .relisted: return 1
        case .priceRise: return 0
        }
    }
}

/// What iPadn last saw of a followed app in one storefront.
struct WatchRecord: Codable, Equatable {
    var id: String
    var country: String
    var version = ""
    var price: Double?
    var currency = ""
    var delisted = false
    var history: [PricePoint] = []
    var started: Date
    var checked: Date
    /// The most notable change of the latest check that found one.
    var change: WatchChange?
    var changed: Date?
    /// Only notify about a price drop once the price is at or below this.
    var target: Double?

    var key: String { Self.key(id: id, country: country) }
    static func key(id: String, country: String) -> String { id + "|" + country.uppercased() }
    var listed: Bool { !version.isEmpty || price != nil }
    /// A change from the last week, for the list.
    func recentChange(now: Date = Date()) -> WatchChange? {
        guard let change, let changed, now.timeIntervalSince(changed) < 7 * 86400 else { return nil }
        return change
    }
}

enum WatchService {
    static let historyLimit = 400

    /// Folds a fresh lookup into the record. A nil listing means the
    /// storefront no longer lists the app; it only counts as a removal once
    /// the app was seen listed there.
    static func update(_ record: WatchRecord?, id: String, country: String, listing: StoreApp?,
                       now: Date = Date()) -> (record: WatchRecord, changes: [WatchChange]) {
        var next = record ?? WatchRecord(id: id, country: country.uppercased(), started: now, checked: now)
        next.checked = now
        var changes: [WatchChange] = []
        if let listing {
            if record?.delisted == true { changes.append(.relisted) }
            next.delisted = false
            if let old = record?.version, VersionOrder.isNewer(listing.version, than: old) {
                changes.append(.newVersion(listing.version))
            }
            if !listing.version.isEmpty { next.version = listing.version }
            if let price = listing.priceValue, price >= 0 {
                let currency = listing.currency ?? next.currency
                if !next.currency.isEmpty, currency != next.currency {
                    // The storefront changed currency: earlier prices no longer compare.
                    next.history = []; next.price = nil; next.target = nil
                }
                if let old = next.price, !same(old, price) {
                    changes.append(price == 0 ? .free(from: old) : price < old ? .priceDrop(from: old, to: price)
                                   : .priceRise(from: old, to: price))
                }
                if next.history.last.map({ !same($0.price, price) }) ?? true {
                    next.history.append(PricePoint(date: now, price: price))
                    next.history = Array(next.history.suffix(historyLimit))
                }
                next.price = price
                next.currency = currency
            }
        } else if record?.listed == true, record?.delisted == false {
            next.delisted = true
            changes.append(.delisted)
        }
        if let notable = changes.max(by: { $0.rank < $1.rank }) {
            next.change = notable; next.changed = now
        }
        return (next, changes)
    }

    private static func same(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.000_1 }

    /// Whether a change is worth a notification given the record's target
    /// price: with a target, a drop that stays above it is not.
    static func notifies(_ change: WatchChange, target: Double?) -> Bool {
        guard let target, case .priceDrop(_, let price) = change else { return true }
        return price <= target + 0.000_1
    }

    /// "免费" for zero, else the amount in its currency ("¥18", "$2.99").
    /// Words follow the interface language; `locale` only shapes the number.
    static func format(_ price: Double, currency: String, locale: Locale = AppText.formattingLocale) -> String {
        if price == 0 { return AppText.text("免费") }
        let whole = price.rounded() == price
        return formatters.withLock { cache in
            let key = locale.identifier + "|" + currency + (whole ? "|0" : "|2")
            let formatter = cache[key] ?? {
                let formatter = NumberFormatter()
                formatter.numberStyle = .currency
                formatter.locale = locale
                if !currency.isEmpty { formatter.currencyCode = currency }
                formatter.minimumFractionDigits = whole ? 0 : 2
                formatter.maximumFractionDigits = 2
                return formatter
            }()
            cache[key] = formatter
            return formatter.string(from: NSNumber(value: price)) ?? String(format: "%.2f", price)
        }
    }
    /// Building a NumberFormatter is slow; rows and chart labels format many prices.
    private static let formatters = NSLockedValue([String: NumberFormatter]())

    /// A sentence for a notification, or nil when the change is not worth one.
    /// Written in the interface language; `locale` formats the amounts.
    static func message(_ change: WatchChange, currency: String, locale: Locale = AppText.formattingLocale) -> String? {
        switch change {
        case .newVersion(let version): return AppText.text("有新版本 \(version)")
        case .priceDrop(let from, let to): return AppText.text("降价：\(format(from, currency: currency, locale: locale)) → \(format(to, currency: currency, locale: locale))")
        case .free(let from): return AppText.text("限免：原价 \(format(from, currency: currency, locale: locale))，现在免费")
        case .delisted: return AppText.text("已从 App Store 下架，获取过的账号仍可下载，建议尽快备份")
        case .relisted: return AppText.text("已重新上架")
        case .priceRise: return nil
        }
    }
}

enum PurchaseExport {
    /// Caller supplies only the current account's saved Commerce ledger, never the independent RAP import.
    static func csv(_ apps: [OwnedApp], listed: [String: Bool], downloaded: Set<String>,
                    locale: Locale = AppText.locale, invoices: [PurchaseLedgerInvoice] = []) -> String {
        var rows = [[AppText.text("名称", in: locale), AppText.text("App ID", in: locale), AppText.text("Bundle ID", in: locale),
                     AppText.text("版本", in: locale), AppText.text("购买日期", in: locale), AppText.text("商店状态", in: locale),
                     AppText.text("已下载", in: locale)]]
        // Keep the original seven-column format for callers without saved ledger invoices.
        if !invoices.isEmpty {
            rows[0] += [AppText.text("关联状态", in: locale), AppText.text("内购商品名", in: locale),
                        AppText.text("订单号", in: locale), AppText.text("明细日期原文", in: locale),
                        AppText.text("金额原文", in: locale), AppText.text("类型", in: locale),
                        AppText.text("订阅历史描述（非当前权益）", in: locale),
                        AppText.text("账单行标识", in: locale), AppText.text("父 App ID（已验证）", in: locale)]
        }
        typealias Detail = (invoice: PurchaseLedgerInvoice, line: PurchaseLedgerLine)
        let appIDs = Set(apps.map(\.id))
        var linked: [String: [Detail]] = [:]
        var unlinked: [Detail] = []
        for invoice in CommercePurchaseHistory.mergeLedgerInvoices(invoices) {
            for line in invoice.lines {
                let detail = (invoice: invoice, line: line)
                if let parent = line.parentAppID, !parent.isEmpty,
                   parent.allSatisfy({ $0.isASCII && $0.isNumber }), appIDs.contains(parent) {
                    linked[parent, default: []].append(detail)
                } else { unlinked.append(detail) }
            }
        }
        func fields(_ detail: Detail, associated: Bool) -> [String] {
            [AppText.text(associated ? "已关联" : "未关联", in: locale), detail.line.name,
             detail.invoice.order ?? "", detail.line.date ?? "", detail.line.amount ?? "", detail.line.kind ?? "",
             detail.line.subscription ?? "", detail.line.id, detail.line.parentAppID ?? ""]
        }
        var date = Date.FormatStyle().year().month(.twoDigits).day(.twoDigits).locale(locale)
        date.timeZone = TimeZone(secondsFromGMT: 0)!
        for app in apps {
            let status = listed[app.id].map { $0 ? AppText.text("在售", in: locale) : AppText.text("已下架", in: locale) } ?? AppText.text("未检查", in: locale)
            let appFields = [app.name, app.id, app.bundleID, app.version, app.purchaseDate.map { $0.formatted(date) } ?? "",
                             status, downloaded.contains(app.id) ? AppText.text("是", in: locale) : AppText.text("否", in: locale)]
            if invoices.isEmpty {
                rows.append(appFields)
            } else if let details = linked[app.id], !details.isEmpty {
                for detail in details { rows.append(appFields + fields(detail, associated: true)) }
            } else {
                rows.append(appFields + [AppText.text("无已关联内购", in: locale)] + Array(repeating: "", count: 8))
            }
        }
        for detail in unlinked { rows.append(Array(repeating: "", count: 7) + fields(detail, associated: false)) }
        return rows.map { $0.map(field).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }

    /// Formula protection precedes RFC4180 escaping, including leading whitespace/control characters.
    static func field(_ value: String) -> String {
        let probe = value.drop(while: { $0.isWhitespace || $0.unicodeScalars.allSatisfy { $0.value < 32 } })
        let safe = probe.first.map { "=+-@".contains($0) } == true ? "'" + value : value
        guard safe.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return safe }
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
