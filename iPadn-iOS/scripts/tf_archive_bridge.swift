// iPadn compatibility API. Kept in the AppleAuth Swift product so its dynamic
// link has real references to the C bridge, not only references in a downstream
// TestFlightKit product. Public, non-inlinable forwarding methods deliberately
// keep native archive ownership on this side of the package boundary.
@_silgen_name("tf_add_sinf")
private func addSinfC(_ path: UnsafePointer<CChar>?, _ entry: UnsafePointer<CChar>?,
                      _ data: UnsafePointer<UInt8>?, _ size: UInt32) -> Int32
@_silgen_name("tf_zip_open_read")
private func openReadC(_ path: UnsafePointer<CChar>?) -> OpaquePointer?
@_silgen_name("tf_zip_close_read")
private func closeReadC(_ handle: OpaquePointer?)
@_silgen_name("tf_zip_count")
private func countC(_ handle: OpaquePointer?) -> Int32
@_silgen_name("tf_zip_name")
private func nameC(_ handle: OpaquePointer?, _ index: UInt32) -> UnsafePointer<CChar>?
@_silgen_name("tf_zip_read")
private func readC(_ handle: OpaquePointer?, _ entry: UnsafePointer<CChar>?,
                   _ data: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
                   _ size: UnsafeMutablePointer<UInt32>?) -> Int32
@_silgen_name("tf_free")
private func freeC(_ pointer: UnsafeMutableRawPointer?)
@_silgen_name("tf_last_error")
private func lastErrorC() -> UnsafePointer<CChar>?

public enum TFArchiveBridge {
    public static func addSinf(_ path: UnsafePointer<CChar>?, _ entry: UnsafePointer<CChar>?,
                               _ data: UnsafePointer<UInt8>?, _ size: UInt32) -> Int32 {
        addSinfC(path, entry, data, size)
    }
    public static func openRead(_ path: UnsafePointer<CChar>?) -> OpaquePointer? { openReadC(path) }
    public static func closeRead(_ handle: OpaquePointer?) { closeReadC(handle) }
    public static func count(_ handle: OpaquePointer?) -> Int32 { countC(handle) }
    /// Borrowed until handle is closed; callers must copy before then.
    public static func name(_ handle: OpaquePointer?, _ index: UInt32) -> UnsafePointer<CChar>? {
        nameC(handle, index)
    }
    /// Caller owns a successful read buffer and must call free exactly once.
    public static func read(_ handle: OpaquePointer?, _ entry: UnsafePointer<CChar>?,
                            _ data: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
                            _ size: UnsafeMutablePointer<UInt32>?) -> Int32 {
        readC(handle, entry, data, size)
    }
    public static func free(_ pointer: UnsafeMutableRawPointer?) { freeC(pointer) }
    /// Thread-local borrowed text; close/free preserve the previous error.
    public static func lastError() -> UnsafePointer<CChar>? { lastErrorC() }
}
