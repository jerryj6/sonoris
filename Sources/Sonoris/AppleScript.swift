import Foundation

enum ASErr: Error, CustomStringConvertible {
    case compile(String), exec(String), musicNotRunning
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
    private struct Stat { var count = 0; var totalMs = 0.0; var maxMs = 0.0; var lastMs = 0.0 }
    private let lock = NSLock()
    private var stats: [String: Stat] = [:]

    func record(label: String, ms: Double) {
        lock.lock()
        var s = stats[label] ?? Stat()
        s.count += 1; s.totalMs += ms; s.lastMs = ms; if ms > s.maxMs { s.maxMs = ms }
        stats[label] = s
        lock.unlock()
        if ms > 80.0 { NSLog("[Sonoris-Perf] %@ %.1f ms", label, ms) }
    }

    func snapshotDict() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return stats.mapValues { s in
            ["count": s.count,
             "avgMs": ((s.count > 0 ? s.totalMs / Double(s.count) : 0) * 10).rounded() / 10,
             "maxMs": (s.maxMs * 10).rounded() / 10,
             "lastMs": (s.lastMs * 10).rounded() / 10]
        }
    }
}

final class AppleScript: @unchecked Sendable {
    static let shared = AppleScript()
    private struct Job {
        let label: String
        let work: (AppleScript) -> Result<NSAppleEventDescriptor, Error>
        let done: (Result<NSAppleEventDescriptor, Error>) -> Void
    }

    private let cond = NSCondition()
    private var highQ: [Job] = [], lowQ: [Job] = []
    private var cache: [String: NSAppleScript] = [:]

    private init() {
        let t = Thread { [weak self] in self?.loop() }
        t.name = "sonoris.as"; t.qualityOfService = .userInteractive; t.start()
    }

    private func loop() {
        while true {
            autoreleasepool {
                cond.lock()
                while highQ.isEmpty && lowQ.isEmpty { cond.wait() }
                let job = highQ.isEmpty ? lowQ.removeFirst() : highQ.removeFirst()
                cond.unlock()
                let t0 = CFAbsoluteTimeGetCurrent()
                let res = job.work(self)
                PerfMetrics.shared.record(label: job.label, ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000)
                job.done(res)
            }
        }
    }

    private func compile(_ src: String, cacheable: Bool) throws -> NSAppleScript {
        if cacheable, let c = cache[src] { return c }
        var err: NSDictionary?
        guard let s = NSAppleScript(source: src) else { throw ASErr.compile("init failed") }
        s.compileAndReturnError(&err)
        if let err { throw ASErr.compile(err.description) }
        if cacheable { if cache.count >= 48 { cache.removeAll(keepingCapacity: true) }; cache[src] = s }
        return s
    }

    private func run(_ src: String, cacheable: Bool) throws -> NSAppleEventDescriptor {
        let s = try compile(src, cacheable: cacheable)
        var err: NSDictionary?
        let r = s.executeAndReturnError(&err)
        if let err { throw ASErr.exec((err[NSAppleScript.errorMessage] as? String) ?? err.description) }
        return r
    }

    private func runHandler(_ name: String, args: [NSAppleEventDescriptor], src: String) throws -> NSAppleEventDescriptor {
        let s = try compile(src, cacheable: true)
        let ev = NSAppleEventDescriptor(eventClass: 0x61736372, eventID: 0x70736272,
                                        targetDescriptor: .null(), returnID: AEReturnID(kAutoGenerateReturnID),
                                        transactionID: AETransactionID(kAnyTransactionID))
        ev.setDescriptor(NSAppleEventDescriptor(string: name), forKeyword: 0x736E616D)
        let list = NSAppleEventDescriptor.list()
        for (i, a) in args.enumerated() { list.insert(a, at: i + 1) }
        ev.setDescriptor(list, forKeyword: 0x2D2D2D2D)
        var err: NSDictionary?
        let r = s.executeAppleEvent(ev, error: &err)
        if let err { throw ASErr.exec((err[NSAppleScript.errorMessage] as? String) ?? err.description) }
        return r
    }

    private func enqueue(_ label: String, priority: Bool, _ work: @escaping (AppleScript) -> Result<NSAppleEventDescriptor, Error>) throws -> NSAppleEventDescriptor {
        let sem = DispatchSemaphore(value: 0)
        var out: Result<NSAppleEventDescriptor, Error> = .failure(ASErr.exec("timed out"))
        let lock = NSLock()
        var timedOut = false
        cond.lock()
        // Prevent duplicate low-priority polls from stacking if Music stalls
        if !priority && lowQ.count >= 4 {
            lowQ.removeAll { $0.label == label }
        }
        let j = Job(label: label, work: work) { res in
            lock.lock()
            if !timedOut { out = res }
            lock.unlock()
            sem.signal()
        }
        if priority { highQ.append(j) } else { lowQ.append(j) }
        cond.signal(); cond.unlock()
        if sem.wait(timeout: .now() + 8.0) == .timedOut {
            lock.lock(); timedOut = true; lock.unlock()
            NSLog("[Sonoris] AppleScript job %@ timed out after 8s", label)
            throw ASErr.exec("AppleScript timed out (\(label))")
        }
        return try out.get()
    }

    func execute(_ source: String, priority: Bool = true, cacheable: Bool = false, label: String? = nil) throws -> NSAppleEventDescriptor {
        try enqueue(label ?? (priority ? "as.high" : "as.bg"), priority: priority) { me in
            Result { try me.run(source, cacheable: cacheable) }
        }
    }

    func executeBackground(_ source: String, cacheable: Bool = false, label: String = "as.bg") throws -> NSAppleEventDescriptor {
        try execute(source, priority: false, cacheable: cacheable, label: label)
    }

    func callHandler(_ name: String, args: [NSAppleEventDescriptor], inSource source: String, priority: Bool = true) throws -> NSAppleEventDescriptor {
        try enqueue("as.\(name)", priority: priority) { me in
            Result { try me.runHandler(name, args: args, src: source) }
        }
    }

    static func string(_ d: NSAppleEventDescriptor?, at i: Int) -> String? { d?.atIndex(i)?.stringValue }
    static func double(_ d: NSAppleEventDescriptor?, at i: Int) -> Double? { d?.atIndex(i)?.doubleValue }
    static func int(_ d: NSAppleEventDescriptor?, at i: Int) -> Int? { d?.atIndex(i).map { Int($0.int32Value) } }
    static func bool(_ d: NSAppleEventDescriptor?, at i: Int) -> Bool? { d?.atIndex(i)?.booleanValue }
    static func code(_ d: NSAppleEventDescriptor?, at i: Int) -> OSType? { d?.atIndex(i).flatMap { $0.enumCodeValue != 0 ? $0.enumCodeValue : $0.typeCodeValue } }
    static func osTypeString(_ code: OSType) -> String {
        var c = code.bigEndian
        return String(bytes: withUnsafeBytes(of: &c) { Array($0) }, encoding: .ascii) ?? "?"
    }
}
