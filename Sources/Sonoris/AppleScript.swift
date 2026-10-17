import Foundation

// Serial executor for NSAppleScript. All calls hop onto `queue`; NSAppleScript
// is not thread-safe so everything is funnelled through one context.
enum ASErr: Error, CustomStringConvertible {
    case compile(String)
    case exec(String)
    case musicNotRunning

    var description: String {
        switch self {
        case .compile(let m): return "compile: \(m)"
        case .exec(let m): return m
        case .musicNotRunning: return "Music is not running"
        }
    }
}

final class AppleScript: @unchecked Sendable {
    static let shared = AppleScript()
    let queue = DispatchQueue(label: "musicrelay.as", qos: .userInitiated)
    private var cache: [String: NSAppleScript] = [:]

    /// Execute `source`, returning the result descriptor. `key` enables a
    /// compiled-script cache keyed by source text.
    private func run(_ source: String, cacheable: Bool) throws -> NSAppleEventDescriptor {
        let script: NSAppleScript
        if cacheable, let cached = cache[source] {
            script = cached
        } else {
            var err: NSDictionary?
            guard let s = NSAppleScript(source: source) else {
                throw ASErr.compile("NSAppleScript init failed")
            }
            s.compileAndReturnError(&err)
            if let err { throw ASErr.compile(err.description) }
            script = s
            if cacheable { cache[source] = script }
        }
        var err: NSDictionary?
        let result = script.executeAndReturnError(&err)
        if let err {
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? err.description
            throw ASErr.exec(msg)
        }
        return result
    }

    func execute(_ source: String) throws -> NSAppleEventDescriptor {
        try queue.sync { try run(source, cacheable: true) }
    }

    /// Async convenience
    func executeAsync(_ source: String) async throws -> NSAppleEventDescriptor {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                cont.resume(with: Result { try self.run(source, cacheable: true) })
            }
        }
    }

    // MARK: - Descriptor helpers

    static func string(_ d: NSAppleEventDescriptor?, at index: Int) -> String? {
        d?.atIndex(index)?.stringValue
    }
    static func double(_ d: NSAppleEventDescriptor?, at index: Int) -> Double? {
        d?.atIndex(index)?.doubleValue
    }
    static func int(_ d: NSAppleEventDescriptor?, at index: Int) -> Int? {
        guard let v = d?.atIndex(index) else { return nil }
        return Int(v.int32Value)
    }
    static func bool(_ d: NSAppleEventDescriptor?, at index: Int) -> Bool? {
        d?.atIndex(index)?.booleanValue
    }
    static func code(_ d: NSAppleEventDescriptor?, at index: Int) -> OSType? {
        let v = d?.atIndex(index)
        return v?.enumCodeValue ?? v?.typeCodeValue
    }

    static func osTypeString(_ code: OSType) -> String {
        var c = code.bigEndian
        return String(bytes: withUnsafeBytes(of: &c) { Array($0) }, encoding: .ascii) ?? "?"
    }
}
