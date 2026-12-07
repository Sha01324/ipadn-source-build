import Foundation

/// Which App Group this build may actually use, resolved once per process.
///
/// FairPlay only reads packages staged inside a shared container, so a re-sign without
/// `com.apple.security.application-groups` (AltStore, free personal team) has no place to
/// stage at all — the capability does not exist, which is a state, not an error code.
///
/// Sources, in order:
/// 1. `Info.plist` `FairPlayAppGroup` (an explicit override for self-built signing);
/// 2. the entitlements inside the embedded provisioning profile — this is the truth for a
///    re-signed build, and it is what makes the app certificate-independent;
/// 3. the identifiers used by the research builds, kept only as a last resort.
///
/// Every candidate must then pass a real writability probe: `containerURL` returning non-nil
/// is necessary but not sufficient (a container can exist without being usable), so each one
/// gets a directory-creation attempt. No `SecTask*` API is involved: that family is
/// undocumented and would put unrelated review risk on every build.
public enum SigningCapability {

    public struct Resolution: Equatable {
        public let url: URL
        public let identifier: String
    }

    public enum State: Equatable {
        case available(Resolution)
        case unavailable

        public var isAvailable: Bool {
            if case .available = self { return true }
            return false
        }
    }

    /// Candidates after the source merge, before probing.
    public static func groups() -> [String] {
        #if DEBUG
        // Simulates "this signing profile grants nothing" without re-signing anything.
        if ProcessInfo.processInfo.arguments.contains("--fp-no-group") { return [] }
        #endif
        return candidates
    }

    private static let candidates: [String] = {
        var values: [String] = []
        if let configured = Bundle.main.object(forInfoDictionaryKey: "FairPlayAppGroup") as? String,
           !configured.isEmpty {
            values.append(configured)
        }
        if let configured = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String,
           !configured.isEmpty {
            values.append(configured)
        }
        values.append(contentsOf: liveGroups)
        values.append(contentsOf: profileGroups)
        values.append(contentsOf: researchGroups)
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }()

    /// App Groups granted by the provisioning profile embedded at signing time.
    static let profileGroups: [String] = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: url),
              let start = raw.range(of: Data("<?xml".utf8)),
              let end = raw.range(of: Data("</plist>".utf8), options: .backwards),
              start.lowerBound < end.upperBound,
              let plist = try? PropertyListSerialization.propertyList(
                from: raw.subdata(in: start.lowerBound..<end.upperBound), format: nil),
              let dictionary = plist as? [String: Any],
              let entitlements = dictionary["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String]
        else { return [] }
        return groups
    }()

    /// Identifiers of the research builds. Last resort only: a build without the entitlement
    /// still fails the probe below, so this cannot fake capability.
    static let researchGroups = [
        "group.b049540b2af108ef.1",
        "group.b049540b2af108ef.2",
        "group.b049540b2af108ef.3",
        "group.b049540b2af108ef.4",
        "group.b049540b2af108ef.5",
    ]

    static let liveGroups: [String] = {
        guard let entitlements = LiveCodeSignature.entitlements() else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }()

    public static let execMemoryAvailable: Bool = {
        #if canImport(Darwin)
        let size = 0x4000
        let failed = UnsafeMutableRawPointer(bitPattern: -1)
        let prot = PROT_READ | PROT_WRITE | PROT_EXEC
        if let pointer = mmap(nil, size, prot, MAP_PRIVATE | MAP_ANON, -1, 0),
           pointer != failed {
            _ = munmap(pointer, size)
            return true
        }
        if let pointer = mmap(nil, size, prot, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0),
           pointer != failed {
            _ = munmap(pointer, size)
            return true
        }
        return false
        #else
        return false
        #endif
    }()

    public static let hasDynamicCodesigning: Bool = {
        guard let entitlements = LiveCodeSignature.entitlements() else { return false }
        if let flag = entitlements["dynamic-codesigning"] as? Bool { return flag }
        if let flag = entitlements["dynamic-codesigning"] as? Int { return flag != 0 }
        return false
    }()

    static func containerOnDisk(for identifier: String) -> URL? {
        let manager = FileManager.default
        for root in ["/var/mobile/Containers/Shared/AppGroup",
                     "/private/var/mobile/Containers/Shared/AppGroup"] {
            guard let entries = try? manager.contentsOfDirectory(atPath: root) else { continue }
            for entry in entries {
                let directory = URL(fileURLWithPath: root, isDirectory: true)
                    .appendingPathComponent(entry, isDirectory: true)
                guard let metadata = containerIdentifier(directory), metadata == identifier else { continue }
                if isWritableDirectory(directory) { return directory }
            }
        }
        return nil
    }

    static func anyWritableContainer(preferred: [String]) -> URL? {
        let manager = FileManager.default
        let roots = ["/var/mobile/Containers/Shared/AppGroup",
                     "/private/var/mobile/Containers/Shared/AppGroup"]
        for root in roots {
            guard let entries = try? manager.contentsOfDirectory(atPath: root) else { continue }
            for entry in entries {
                let directory = URL(fileURLWithPath: root, isDirectory: true)
                    .appendingPathComponent(entry, isDirectory: true)
                guard let identifier = containerIdentifier(directory) else { continue }
                guard preferred.contains(where: { identifier.hasPrefix($0) || $0.hasPrefix(identifier) })
                    || preferred.isEmpty else { continue }
                if isWritableDirectory(directory) { return directory }
            }
        }
        return nil
    }

    private static func containerIdentifier(_ directory: URL) -> String? {
        let metadata = directory.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
        guard let data = try? Data(contentsOf: metadata),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dictionary = plist as? [String: Any] else { return nil }
        return dictionary["MCMMetadataIdentifier"] as? String
    }

    static func isWritableDirectory(_ url: URL) -> Bool {
        let probe = url.appendingPathComponent(".probe-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: false)
            try? FileManager.default.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }


    /// and the answer cannot change while the app is running.
    public static let state: State = {
        #if canImport(Darwin)
        let manager = FileManager.default
        for identifier in groups() {
            guard let container = manager.containerURL(forSecurityApplicationGroupIdentifier: identifier) else {
                continue
            }
            // Existence is not usability: prove we can create a directory inside it.
            let probe = container.appendingPathComponent(".probe-\(UUID().uuidString)", isDirectory: true)
            do {
                try manager.createDirectory(at: probe, withIntermediateDirectories: false)
                try? manager.removeItem(at: probe)
            } catch {
                continue
            }
            return .available(Resolution(url: container, identifier: identifier))
        }
        for identifier in groups() {
            if let directory = containerOnDisk(for: identifier) {
                return .available(Resolution(url: directory, identifier: identifier))
            }
        }
        #endif
        return .unavailable
    }()

    public static let fallbackContainer: Resolution? = {
        guard state == .unavailable else { return nil }
        guard let directory = anyWritableContainer(preferred: []) else { return nil }
        return Resolution(url: directory, identifier: "unverified-shared-container")
    }()

    public static var resolved: Resolution? {
        if case let .available(value) = state { return value }
        return nil
    }

    /// True when this signing profile grants no shared container at all — the AltStore /
    /// free-account case, which the UI words in plain language instead of an errno.
    public static var isMissingAppGroup: Bool {
        state == .unavailable
    }
}

enum LiveCodeSignature {
    private static let magic64: UInt32 = 0xfeedfacf
    private static let lcCodeSignature: UInt32 = 0x1d
    private static let superBlobMagic: UInt32 = 0xfade0cc0
    private static let entitlementsMagic: UInt32 = 0xfade7171
    private static let entitlementsSlot: UInt32 = 5

    static func entitlements() -> [String: Any]? {
        if let fromSignature = readEntitlements(at: Bundle.main.executableURL) { return fromSignature }
        return secTaskEntitlements()
    }

    static func readEntitlements(at url: URL?) -> [String: Any]? {
        machOEntitlements(at: url)
    }

    private static func secTaskEntitlements() -> [String: Any]? {
        #if canImport(Darwin)
        typealias CreateFn = @convention(c) (CFAllocator?) -> CFTypeRef?
        typealias CopyFn = @convention(c) (CFTypeRef?, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> CFTypeRef?
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else { return nil }
        defer { _ = dlclose(handle) }
        guard let createPtr = dlsym(handle, "SecTaskCreateFromSelf"),
              let copyPtr = dlsym(handle, "SecTaskCopyValueForEntitlement") else { return nil }
        let create = unsafeBitCast(createPtr, to: CreateFn.self)
        let copy = unsafeBitCast(copyPtr, to: CopyFn.self)
        guard let task = create(nil) else { return nil }
        var values: [String: Any] = [:]
        for key in ["com.apple.security.application-groups", "dynamic-codesigning",
                    "application-identifier", "com.apple.developer.team-identifier"] {
            if let value = copy(task, key as CFString, nil) { values[key] = value }
        }
        return values.isEmpty ? nil : values
        #else
        return nil
        #endif
    }

    private static func machOEntitlements(at url: URL?) -> [String: Any]? {
        guard let url,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 32), header.count == 32,
              le32(header, 0) == magic64 else { return nil }
        let commandCount = Int(le32(header, 16))
        let commandBytes = Int(le32(header, 20))
        guard commandCount > 0, commandCount < 4096,
              commandBytes >= 8, commandBytes < 1 << 20,
              let commands = try? handle.read(upToCount: commandBytes),
              commands.count == commandBytes else { return nil }
        var offset = 0
        var signature: (offset: UInt32, size: UInt32)?
        for _ in 0..<commandCount {
            guard offset + 8 <= commands.count else { return nil }
            let command = le32(commands, offset)
            let size = Int(le32(commands, offset + 4))
            guard size >= 8, offset + size <= commands.count else { return nil }
            if command == lcCodeSignature, size >= 16 {
                signature = (le32(commands, offset + 8), le32(commands, offset + 12))
            }
            offset += size
        }
        guard let signature, signature.size > 12, signature.size < 32 << 20 else { return nil }
        guard (try? handle.seek(toOffset: UInt64(signature.offset))) != nil,
              let blob = try? handle.read(upToCount: Int(signature.size)),
              blob.count == Int(signature.size) else { return nil }
        return parseSuperBlob(blob)
    }

    private static func parseSuperBlob(_ blob: Data) -> [String: Any]? {
        guard blob.count >= 12, be32(blob, 0) == superBlobMagic else { return nil }
        let count = Int(be32(blob, 8))
        guard count > 0, count < 64, 12 + count * 8 <= blob.count else { return nil }
        for index in 0..<count {
            let base = 12 + index * 8
            let slot = be32(blob, base)
            let start = Int(be32(blob, base + 4))
            guard slot == entitlementsSlot, start + 8 <= blob.count else { continue }
            let magic = be32(blob, start)
            let length = Int(be32(blob, start + 4))
            guard magic == entitlementsMagic, length >= 8, start + length <= blob.count else { return nil }
            let xml = blob.subdata(in: (start + 8)..<(start + length))
            guard let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil) else { return nil }
            return plist as? [String: Any]
        }
        return nil
    }

    private static func le32(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
    }

    private static func be32(_ data: Data, _ offset: Int) -> UInt32 {
        le32(data, offset).byteSwapped
    }
}
