import Foundation
import CoreFoundation

/// A separate RAP source, never associated with AppleService's active account.
struct PurchaseLedgerLine: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let date: String?
    let amount: String?
    let kind: String?
    let mediaType: String?
    let subscription: String?
    let isFree: Bool?
    let isCredit: Bool?
}

struct PurchaseLedgerInvoice: Codable, Equatable, Identifiable {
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
            for line in invoice.lines {
                rows.append([source, invoice.order ?? invoice.id, invoice.date ?? "", invoice.amount ?? "", flag(invoice.pending), line.id, line.name, line.date ?? "", line.amount ?? "", line.kind ?? "", line.mediaType ?? "", line.subscription ?? "", flag(line.isFree), flag(line.isCredit)])
            }
        }
        return Data(("\u{FEFF}" + rows.map { $0.map(cell).joined(separator: ",") }.joined(separator: "\r\n")).utf8)
    }
}

/// Injected only in the RAP main frame. Account identifiers, cookies and XSRF stay inside WebKit.
/// Observing a request does not start synchronization; run() is invoked only by the native button.
enum PurchaseLedgerWebScript {
    static let observer = #"""
    (() => {
      'use strict';
      if (location.protocol !== 'https:' || location.hostname !== 'reportaproblem.apple.com' || window.top !== window) return;
      const endpoint = location.origin + '/api/purchase/search';
      const send = value => window.webkit.messageHandlers.purchaseLedger.postMessage(value);
      const documentID = crypto.randomUUID();
      const originalFetch = window.fetch.bind(window);
      let context = null, signature = '', serial = 0, aborter = null;
      const allowed = ['x-apple-xsrf-token', 'x-apple-rap2-api', 'content-type'];
      const matches = url => { try { return new URL(url, location.href).href === endpoint; } catch (_) { return false; } };
      function observe(body, headers) {
        try {
          const parsed = JSON.parse(body);
          const keys = Object.keys(parsed).sort();
          if (keys.length !== 1 || !['dsid','dsids'].includes(keys[0])) return;
          const value = parsed[keys[0]];
          const valid = x => typeof x === 'string' && /^[0-9]{1,32}$/.test(x);
          if (!(keys[0] === 'dsid' ? valid(value) : Array.isArray(value) && value.length > 0 && value.length <= 20 && value.every(valid))) return;
          const safeHeaders = {};
          const h = new Headers(headers);
          for (const name of allowed) { const v = h.get(name); if (v) safeHeaders[name] = v; }
          if (!safeHeaders['x-apple-xsrf-token'] || !safeHeaders['x-apple-rap2-api']) return;
          const nextSignature = JSON.stringify(parsed);
          if (signature && signature !== nextSignature) {
            serial++; if (aborter) aborter.abort(); context = null;
            send({kind:'changed', documentID});
          }
          signature = nextSignature;
          context = {body:parsed, headers:safeHeaders};
          send({kind:'ready', documentID});
        } catch (_) { /* No response, account identifier or error text is reported. */ }
      }
      window.fetch = async function(input, init) {
        let request;
        try { request = new Request(input, init); } catch (_) { return originalFetch(input, init); }
        const candidate = request.method === 'POST' && matches(request.url);
        if (!candidate && !['GET','HEAD'].includes(request.method)) throw new Error('Read-only purchase viewer');
        const text = candidate ? request.clone().text() : null;
        const response = await originalFetch(input, init);
        if (candidate && response.ok && matches(response.url)) {
          try { observe(await text, request.headers); } catch (_) {}
        }
        return response;
      };
      const open = XMLHttpRequest.prototype.open;
      const setHeader = XMLHttpRequest.prototype.setRequestHeader;
      const xhrSend = XMLHttpRequest.prototype.send;
      const requests = new WeakMap();
      XMLHttpRequest.prototype.open = function(method, url, ...rest) {
        const upper = String(method).toUpperCase();
        if (!['GET','HEAD'].includes(upper) && !(upper === 'POST' && matches(url))) throw new Error('Read-only purchase viewer');
        requests.set(this, {candidate:upper === 'POST' && matches(url), headers:{}});
        return open.call(this, method, url, ...rest);
      };
      XMLHttpRequest.prototype.setRequestHeader = function(name, value) {
        const entry = requests.get(this); const key = String(name).toLowerCase();
        if (entry && allowed.includes(key)) entry.headers[key] = String(value);
        return setHeader.call(this, name, value);
      };
      XMLHttpRequest.prototype.send = function(body) {
        const entry = requests.get(this);
        if (entry && entry.candidate && typeof body === 'string') {
          this.addEventListener('load', () => {
            if (this.status >= 200 && this.status < 300 && matches(this.responseURL)) observe(body, entry.headers);
          }, {once:true});
        }
        return xhrSend.call(this, body);
      };
      function project(root, page) {
        if (!root || !Array.isArray(root.purchases) || typeof root.nextBatchId !== 'string') throw new Error();
        if (root.purchases.length > 1000 || root.nextBatchId.length > 4096) throw new Error();
        const pick = (object, keys) => Object.fromEntries(keys.filter(k => object[k] !== undefined).map(k => [k,object[k]]));
        return {nextBatchId:root.nextBatchId ? 'page-' + page : '', purchases:root.purchases.map(p => {
          if (!p || !Array.isArray(p.plis) || p.plis.length > 5000) throw new Error();
          const invoice = pick(p, ['purchaseId','weborder','invoiceDate','purchaseDate','invoiceAmount','isPendingPurchase']);
          invoice.plis = p.plis.map(item => {
            if (!item || !item.localizedContent) throw new Error();
            const line = pick(item, ['itemId','purchaseId','title','pliDate','amountPaid','lineItemType','isFreePurchase','isCredit']);
            line.localizedContent = pick(item.localizedContent, ['nameForDisplay','mediaType','subscriptionCoverageDescription']);
            if (typeof item.subscriptionInfo === 'string') line.subscriptionInfo = item.subscriptionInfo;
            else if (item.subscriptionInfo && typeof item.subscriptionInfo === 'object' && !Array.isArray(item.subscriptionInfo)) line.subscriptionInfo = pick(item.subscriptionInfo,['subscriptionType']);
            return line;
          }); return invoice;
        })};
      }
      if (navigator.sendBeacon) navigator.sendBeacon = () => false;
      window.__ipadnPurchaseLedger = {
        documentID,
        announce() { if (context) send({kind:'ready', documentID}); },
        cancel() { serial++; if (aborter) aborter.abort(); },
        async run(runID) {
          const mine = ++serial;
          if (!context) { send({kind:'failed', documentID, runID}); return; }
          const saved = context; const source = signature;
          aborter = new AbortController();
          const seen = new Set(); let cursor = null;
          try {
            for (let page=1; page<=1000; page++) {
              if (mine !== serial || source !== signature) return;
              const body = {...saved.body}; if (cursor !== null) body.batchId = cursor;
              const response = await originalFetch(endpoint, {method:'POST', credentials:'same-origin', redirect:'error', headers:saved.headers, body:JSON.stringify(body), signal:aborter.signal});
              if (mine !== serial) return;
              if (!response.ok || !matches(response.url)) throw new Error();
              const text = await response.text(); if (text.length > 8*1024*1024) throw new Error();
              const root = JSON.parse(text);
              if (typeof root.nextBatchId !== 'string' || (root.nextBatchId && seen.has(root.nextBatchId))) throw new Error();
              const batch = project(root,page);
              if (mine !== serial || source !== signature) return;
              send({kind:'batch', documentID, runID, batch});
              if (root.nextBatchId === '') return;
              seen.add(root.nextBatchId); cursor = root.nextBatchId;
            }
            throw new Error();
          } catch (_) { if (mine === serial) send({kind:'failed', documentID, runID}); }
        }
      };
    })();
    """#
}
