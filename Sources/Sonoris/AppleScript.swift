import Foundation

// Priority-ordered serial executor for NSAppleScript with pre-compiled
// handler dispatch and lightweight latency telemetry.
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

final class PerfMetrics: @unchecked Sendable {
    static let shared = PerfMetrics()

    private struct Stat {
        var count: Int = 0
        var totalMs: Double = 0
        var maxMs: Double = 0
        var lastMs: Double = 0
    }

    private let lock = NSLock()
    private var stats: [String: Stat] = [:]

    func record(label: String, ms: Double) {
        lock.lock()
        var s = stats[label] ?? Stat()
        s.count += 1
        s.totalMs += ms
        s.lastMs = ms
        if ms > s.maxMs { s.maxMs = ms }
        stats[label] = s
        lock.unlock()
        if ms > 80.0 {
            NSLog("[Sonoris-Perf] %@ took %.1f ms", label, ms)
        }
    }

    func snapshotDict() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var out: [String: Any] = [:]
        for (k, s) in stats {
            let avg = s.count > 0 ? s.totalMs / Double(s.count) : 0
            out[k] = [
                "count": s.count,
                "avgMs": (avg * 10).rounded() / 10,
                "maxMs": (s.maxMs * 10).rounded() / 10,
                "lastMs": (s.lastMs * 10).rounded() / 10
            ]
        }
        return out
    }
}

final class AppleScript: @unchecked Sendable {
    static let shared = AppleScript()

    private final class Job {
        let label: String
        let work: (AppleScript) -> Result<NSAppleEventDescriptor, Error>
        let completion: (Result<NSAppleEventDescriptor, Error>) -> Void
        init(label: String,
             work: @escaping (AppleScript) -> Result<NSAppleEventDescriptor, Error>,
             completion: @escaping (Result<NSAppleEventDescriptor, Error>) -> Void) {
            self.label = label
            self.work = work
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

                let t0 = CFAbsoluteTimeGetCurrent()
                let result = job.work(self)
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                PerfMetrics.shared.record(label: job.label, ms: ms)
                job.completion(result)
            }
        }
    }

    private func compiledScript(for source: String, cacheable: Bool) throws -> NSAppleScript {
        if cacheable, let cached = cache[source] {
            return cached
        }
        var err: NSDictionary?
        guard let s = NSAppleScript(source: source) else {
            throw ASErr.compile("NSAppleScript init failed")
        }
        s.compileAndReturnError(&err)
        if let err { throw ASErr.compile(err.description) }
        if cacheable {
            if cache.count >= maxCache { cache.removeAll(keepingCapacity: true) }
            cache[source] = s
        }
        return s
    }

    private func run(_ source: String, cacheable: Bool) throws -> NSAppleEventDescriptor {
        let script = try compiledScript(for: source, cacheable: cacheable)
        var err: NSDictionary?
        let result = script.executeAndReturnError(&err)
        if let err {
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? err.description
            throw ASErr.exec(msg)
        }
        return result
    }

    private func runHandler(_ name: String, args: [NSAppleEventDescriptor], inSource source: String) throws -> NSAppleEventDescriptor {
        let script = try compiledScript(for: source, cacheable: true)
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(0x61736372), // kASAppleScriptSuite ('ascr')
            eventID: AEEventID(0x70736272),       // kASSubroutineEvent ('psbr')
            targetDescriptor: NSAppleEventDescriptor.null(),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setDescriptor(NSAppleEventDescriptor(string: name), forKeyword: AEKeyword(0x736E616D)) // keyASSubroutineName ('snam')
        let list = NSAppleEventDescriptor.list()
        for (idx, a) in args.enumerated() {
            list.insert(a, at: idx + 1)
        }
        event.setDescriptor(list, forKeyword: AEKeyword(0x2D2D2D2D)) // keyDirectObject ('----')
        var err: NSDictionary?
        let result = script.executeAppleEvent(event, error: &err)
        if let err {
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? err.description
            throw ASErr.exec(msg)
        }
        return result
    }

    func execute(_ source: String, priority: Bool = true, cacheable: Bool = false, label: String? = nil) throws -> NSAppleEventDescriptor {
        let sem = DispatchSemaphore(value: 0)
        var out: Result<NSAppleEventDescriptor, Error>!
        let jobLabel = label ?? (priority ? "as.high" : "as.bg")
        let job = Job(label: jobLabel, work: { me in
            Result { try me.run(source, cacheable: cacheable) }
        }) { res in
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

    func callHandler(_ name: String, args: [NSAppleEventDescriptor], inSource source: String, priority: Bool = true) throws -> NSAppleEventDescriptor {
        let sem = DispatchSemaphore(value: 0)
        var out: Result<NSAppleEventDescriptor, Error>!
        let job = Job(label: "as.\(name)", work: { me in
            Result { try me.runHandler(name, args: args, inSource: source) }
        }) { res in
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

    func executeBackground(_ source: String, cacheable: Bool = false, label: String = "as.bg") throws -> NSAppleEventDescriptor {
        try execute(source, priority: false, cacheable: cacheable, label: label)
    }

    /// Async convenience
    func executeAsync(_ source: String, priority: Bool = true, cacheable: Bool = false, label: String? = nil) async throws -> NSAppleEventDescriptor {
        try await withCheckedThrowingContinuation { cont in
            let jobLabel = label ?? (priority ? "as.high" : "as.bg")
            let job = Job(label: jobLabel, work: { me in
                Result { try me.run(source, cacheable: cacheable) }
            }) { res in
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
