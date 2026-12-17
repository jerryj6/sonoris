import Foundation

// Priority-ordered serial executor for NSAppleScript.
// NSAppleScript is not thread-safe, so all calls run on one dedicated thread,
// while interactive user commands (play, pause, seek, volume, skip) jump ahead
// of background polling, artwork fetches, and EQ reads.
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

    private final class Job {
        let source: String
        let cacheable: Bool
        let completion: (Result<NSAppleEventDescriptor, Error>) -> Void
        init(source: String, cacheable: Bool, completion: @escaping (Result<NSAppleEventDescriptor, Error>) -> Void) {
            self.source = source
            self.cacheable = cacheable
            self.completion = completion
        }
    }

    private let cond = NSCondition()
    private var highQueue: [Job] = []
    private var lowQueue: [Job] = []
    private var cache: [String: NSAppleScript] = [:]
    private let maxCache = 48

    private init() {
        let worker = Thread { [weak self] in
            self?.workerLoop()
        }
        worker.name = "sonoris.applescript"
        worker.qualityOfService = .userInteractive
        worker.start()
    }

    private func workerLoop() {
        while true {
            autoreleasepool {
                cond.lock()
                while highQueue.isEmpty && lowQueue.isEmpty {
                    cond.wait()
                }
                let job = !highQueue.isEmpty ? highQueue.removeFirst() : lowQueue.removeFirst()
                cond.unlock()

                let result = Result { try self.run(job.source, cacheable: job.cacheable) }
                job.completion(result)
            }
        }
    }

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
            if cacheable {
                if cache.count >= maxCache { cache.removeAll(keepingCapacity: true) }
                cache[source] = script
            }
        }
        var err: NSDictionary?
        let result = script.executeAndReturnError(&err)
        if let err {
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? err.description
            throw ASErr.exec(msg)
        }
        return result
    }

    func execute(_ source: String, priority: Bool = true, cacheable: Bool = false) throws -> NSAppleEventDescriptor {
        let sem = DispatchSemaphore(value: 0)
        var out: Result<NSAppleEventDescriptor, Error>!
        let job = Job(source: source, cacheable: cacheable) { res in
            out = res
            sem.signal()
        }
        cond.lock()
        if priority { highQueue.append(job) } else { lowQueue.append(job) }
        cond.signal()
        cond.unlock()
        sem.wait()
        return try out.get()
    }

    func executeBackground(_ source: String, cacheable: Bool = false) throws -> NSAppleEventDescriptor {
        try execute(source, priority: false, cacheable: cacheable)
    }

    /// Async convenience
    func executeAsync(_ source: String, priority: Bool = true, cacheable: Bool = false) async throws -> NSAppleEventDescriptor {
        try await withCheckedThrowingContinuation { cont in
            let job = Job(source: source, cacheable: cacheable) { res in
                cont.resume(with: res)
            }
            cond.lock()
            if priority { highQueue.append(job) } else { lowQueue.append(job) }
            cond.signal()
            cond.unlock()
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
