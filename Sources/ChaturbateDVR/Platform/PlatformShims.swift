import Foundation

#if !canImport(Combine)
// Minimal stand-ins so model classes compile on Windows/Linux. The web dashboard
// polls state, so no change publishing is needed there.
public protocol ObservableObject: AnyObject {}

@propertyWrapper
public struct Published<Value> {
    public var wrappedValue: Value
    public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
#endif

#if !canImport(CoreGraphics) || !canImport(AVFoundation)
#endif

#if !canImport(CoreGraphics)
/// Stand-in for CGImage on Windows/Linux: just points at a JPEG file on disk.
struct CGImage: @unchecked Sendable {
    let path: String
    var width: Int { 0 }
    var height: Int { 0 }
    init(path: String) { self.path = path }
}
#endif

struct TerminationProgressStatus: Sendable {
    let blockingCount: Int
    let reason: String
}

