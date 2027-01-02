// What an app knew when something went wrong, for the ops responder. COPIED into each app from
// health/responder/report/ios/Sources/CrashReport/CrashReport.swift: edit it there, run its tests, and copy it out
// again with bin/sync-reporters.sh (health responder/README.md § Crash reports).
//
//   CrashReport.start { report in … }          // first thing at launch: past crashes, hangs and kills
//   CrashReport.step("tab-chat")               // what the app was doing; the last ones go with every report
//   CrashReport.failure(error)                 // a failure's report: its chain of errors, this file and line, the steps
//
// NOTHING IN A REPORT IS SOMETHING A PERSON WROTE: numbers, UUIDs, the code's own names. A step is a StaticString,
// so a name made from someone's data does not compile. An exception's own message can quote data, so it is left out
// unless the app says it is only ever its owner's (`ownerOnly`).
//
// iPhone: MetricKit hands over crashes, hangs, CPU and disk kills with every thread, at a later launch. App extensions
// have no MetricKit, so there a signal handler writes the stack of the thread that crashed to a file opened beforehand,
// read at the next start. THE WATCH ALLOWS NEITHER: watchOS ends an app the moment it asks to handle a fatal signal
// (the simulator does not), so only an exception leaves its stack there. A process that ended in front with nothing
// said, for any reason, is reported as `ended`, with its steps; so is one that died before it had finished starting
// (`front` false), and in an app that report is given time to leave before the launch that sends it goes on.
import Foundation
import os
#if os(iOS) && canImport(MetricKit)
import MetricKit
#endif

public struct CrashReport: Codable, Equatable, Sendable {
    public struct Image: Codable, Equatable, Sendable { public var name: String; public var uuid: String? }
    public struct Stack: Codable, Equatable, Sendable { public var crashed: Bool?; public var link: Bool?; public var frames: [[Int]] }
    public struct Exception: Codable, Equatable, Sendable { public var name: String?; public var `class`: String?; public var message: String? }
    public struct Cause: Codable, Equatable, Sendable { public var domain: String; public var code: Int }
    public struct Decode: Codable, Equatable, Sendable { public var type: String; public var path: [String] }
    /// Seconds before the report, the step's name, and a number it carried.
    public struct Step: Codable, Equatable, Sendable {
        public var ago: Double, name: String, number: Double?
        init(ago: Double, name: String, number: Double?) { self.ago = ago; self.name = name; self.number = number }
        public init(from d: Decoder) throws {
            var c = try d.unkeyedContainer()
            ago = try c.decode(Double.self); name = try c.decode(String.self); number = c.isAtEnd ? nil : try c.decode(Double.self)
        }
        public func encode(to e: Encoder) throws {
            var c = e.unkeyedContainer()
            try c.encode(ago); try c.encode(name); if let number { try c.encode(number) }
        }
    }

    public var kind: String
    public var app = Bundle.main.bundleIdentifier, version: String?, build: String?, os: String?, device: String?
    public var signal: Int?, exception_type: Int?, exception_code: Int?, termination: String?, vm_region: String?, exception: Exception?
    public var hang_ms: Double?, cpu_s: Double?, sampled_s: Double?, written_mb: Double?
    /// `next_s`: from an ended run's last step to the launch that reports it. Under a few seconds, the two may have overlapped.
    public var memory_mb: Double?, up_s: Double?, next_s: Double?, front: Bool?, low_power: Bool?, thermal: Int?
    public var at: String?, errors: [Cause]?, decode: Decode?, trace: [[Int]]?, steps: [Step]?
    public var images: [Image]?, threads: [Stack]?, syms: [String: String]?

    init(_ kind: String) { self.kind = kind }

    /// The report as the dictionary an app's own log line carries.
    public var json: [String: Any] {
        (try? JSONEncoder().encode(self)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? ["kind": kind]
    }

    // MARK: a failure

    /// What goes with a failure: every error under it, where it was reported from, the app's state and its last steps.
    public static func failure(_ error: Error? = nil, file: String = #fileID, line: Int = #line) -> CrashReport {
        var r = CrashReport("error")
        r.version = version; r.build = build; r.os = system; r.device = model
        r.at = "\(file):\(line)"
        if let error { r.errors = chain(error); r.decode = decoding(error) }
        r.memory_mb = memory; r.up_s = Date().timeIntervalSince(launched).rounded(); r.front = Trail.shared.front
        let p = ProcessInfo.processInfo
        r.low_power = p.isLowPowerModeEnabled ? true : nil
        r.thermal = p.thermalState.rawValue > 0 ? p.thermalState.rawValue : nil
        r.steps = Trail.shared.steps()
        return r
    }

    static func chain(_ error: Error) -> [Cause] {
        var out: [Cause] = [], next: [Error] = [error]
        while !next.isEmpty, out.count < 10 {
            let error = next.removeFirst(), e = error as NSError
            out.append(Cause(domain: e.domain, code: e.code))
            // The errors a URLError came from, and the stream's own code under it, which tells a refused connection from a reset one.
            next += e.underlyingErrors
            // An error an enum case holds (StoreKitError.systemError), which Swift does not list as an underlying one.
            let held = Mirror(reflecting: error)
            if held.displayStyle == .enum { next += held.children.compactMap { $0.value as? Error } }
            if let stream = e.userInfo["_kCFStreamErrorCodeKey"] as? Int, let d = e.userInfo["_kCFStreamErrorDomainKey"] as? Int {
                out.append(Cause(domain: "CFStream.\(d)", code: stream))
            }
        }
        return out
    }

    /// Where an answer did not decode: the type and the keys down to it. The keys of a dictionary are data, not code, so they go as `*`.
    static func decoding(_ error: Error) -> Decode? {
        let type: Any.Type?, context: DecodingError.Context, last: CodingKey?
        switch error as? DecodingError {
        case .typeMismatch(let t, let c)?: (type, context, last) = (t, c, nil)
        case .valueNotFound(let t, let c)?: (type, context, last) = (t, c, nil)
        case .keyNotFound(let k, let c)?: (type, context, last) = (nil, c, k)
        case .dataCorrupted(let c)?: (type, context, last) = (nil, c, nil)
        default: return nil
        }
        let path = (context.codingPath + (last.map { [$0] } ?? [])).map { k -> String in
            if let i = k.intValue { return String(i) }
            return String(describing: Swift.type(of: k)).contains("Dictionary") ? "*" : k.stringValue
        }
        return Decode(type: type.map { String(describing: $0) } ?? (last == nil ? "corrupted" : "missing"), path: path)
    }

    // MARK: steps

    /// Something the app did: a screen opened, a control pressed, a request answered (its status as the number).
    /// Lower-case words joined by dashes. Written to disk at once, so a crash a moment later still has it.
    public static func step(_ name: StaticString, _ number: Double? = nil) { Trail.shared.add("\(name)", number) }
    public static func step(_ name: StaticString, _ number: Int) { step(name, Double(number)) }

    // MARK: the launch

    /// Reports what ended earlier runs, and watches this one. `ownerOnly`: nobody but the owner runs this app, so the
    /// system's own sentences (an exception's message) may go with a report.
    public static func start(ownerOnly: Bool = false, _ send: @escaping @Sendable (CrashReport) -> Void) {
        startOnly(ownerOnly: ownerOnly, send)
        ready()
    }

    /// `start` for an app that sends what it was told only after this returns. It calls `ready()` once it has.
    public static func startOnly(ownerOnly: Bool = false, _ send: @escaping @Sendable (CrashReport) -> Void) {
        _ = launched   // a static is set when first read, and up_s counts from here
        Trail.shared.begin()
        #if os(iOS) && canImport(MetricKit)
        if !isExtension {
            Metrics.shared.start(ownerOnly, send)
            Trail.shared.settle(only: { Trail.diedStarting($0) }, ownerOnly, send)
            Trail.shared.settle(waiting: 30, ownerOnly, send)   // MetricKit may be about to say what ended the last run
            return
        }
        #endif
        Trail.shared.settle(ownerOnly, send)
    }

    /// When an earlier run died while starting, this one may be about to as well, so its report gets a few seconds to
    /// leave first. Not an extension: the system is waiting on its process and starts another when it does not answer, which
    /// would find this one unstarted and report it dead too. Its report waits in the app's outbox. Then the crash handlers, and the mark that this run got as far as its first turn of the main loop.
    public static func ready() {
        if Trail.shared.toldOfStart, !isExtension, Thread.isMainThread {
            let until = Date().addingTimeInterval(4)
            let timer = Timer(fire: until, interval: 0, repeats: false) { _ in }   // a run loop with nothing in it returns at once
            RunLoop.main.add(timer, forMode: .default)
            while Date() < until, RunLoop.main.run(mode: .default, before: until) {}
            timer.invalidate()
        }
        #if os(iOS) && canImport(MetricKit)
        if isExtension { Handler.install(in: Trail.shared) }
        #else
        Handler.install(in: Trail.shared)
        #endif
        DispatchQueue.main.async { Trail.shared.add(Trail.started, nil) }
    }

    static let launched = Date()
    static let isExtension = Bundle.main.bundlePath.hasSuffix(".appex")
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    static var system: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if os(watchOS)
        let name = "watchOS"
        #elseif os(macOS)
        let name = "macOS"
        #else
        let name = "iOS"
        #endif
        return "\(name) \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
    static let model: String? = {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return sim }
        var u = utsname(); uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }()
    static var memory: Double? {
        #if os(iOS) || os(watchOS)
        return (Double(os_proc_available_memory()) / 1_048_576).rounded()
        #else
        return nil
        #endif
    }
}

// MARK: - the steps on disk

/// One file a run, a line a step, so what a run was doing outlives it. A file is `<start ms>-<pid>.steps`; its first
/// line is the build, version, system, the address of a system function, which is the same until the next restart, and
/// whether this run says so once it has started (a build before that step does not, nor one iOS launched ahead of
/// need, which it may drop unstarted).
final class Trail: @unchecked Sendable {
    static let shared = Trail()
    static let keep = 60
    static let launch = "launch", started = "started", places = ["front", "back"]
    #if DEBUG
    static let debug = true
    #else
    static let debug = false
    #endif
    let dir: URL
    let stem: String
    private let lock = NSLock()
    private var recent: [(Date, String, Double?)] = []
    private var file: FileHandle?
    private var inFront = false
    private var begun = false
    private var told = false
    /// A run that died while starting has been reported by this one.
    var toldOfStart: Bool { lock.lock(); defer { lock.unlock() }; return told }

    init(dir: URL = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("crash-reports-\(Bundle.main.bundleIdentifier ?? "app")")) {
        self.dir = dir
        stem = "\(Int(Date().timeIntervalSince1970 * 1000))-\(getpid())"
    }

    static let prewarmed = ProcessInfo.processInfo.environment["ActivePrewarm"] == "1"

    var front: Bool { lock.lock(); defer { lock.unlock() }; return inFront }

    func begin() {
        lock.lock()
        if begun { lock.unlock(); return }
        begun = true
        // Readable while the device is locked: a crash in the background there is read, and written, just the same.
        var attributes: [FileAttributeKey: Any] = [:]
        #if !os(macOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: attributes)
        let url = dir.appendingPathComponent("\(stem).steps")
        let head = [CrashReport.build ?? "", CrashReport.version ?? "", CrashReport.system, String(Images.anchor),
                    Self.prewarmed ? "" : Self.started].joined(separator: "\t") + "\n"
        FileManager.default.createFile(atPath: url.path, contents: Data(head.utf8), attributes: attributes)
        file = try? FileHandle(forWritingTo: url)
        _ = try? file?.seekToEnd()
        for (d, n, x) in recent { file?.write(Self.line(d, n, x)) }
        lock.unlock()
        add(Self.launch, nil)
        #if os(watchOS)
        let names = ("WKApplicationDidBecomeActiveNotification", "WKApplicationWillResignActiveNotification")
        #else
        let names = ("UIApplicationDidBecomeActiveNotification", "UIApplicationWillResignActiveNotification")
        #endif
        let center = NotificationCenter.default
        center.addObserver(forName: Notification.Name(names.0), object: nil, queue: nil) { [weak self] _ in self?.came(front: true) }
        center.addObserver(forName: Notification.Name(names.1), object: nil, queue: nil) { [weak self] _ in self?.came(front: false) }
        center.addObserver(forName: Notification.Name("UIApplicationDidReceiveMemoryWarningNotification"), object: nil, queue: nil) { [weak self] _ in
            self?.add("memory-warning", CrashReport.memory)
        }
    }

    func came(front: Bool) {
        lock.lock(); inFront = front; lock.unlock()
        add(front ? "front" : "back", nil)
    }

    private static func line(_ d: Date, _ n: String, _ x: Double?) -> Data {
        Data("\(d.timeIntervalSince1970)\t\(n)\t\(x.map { String($0) } ?? "")\n".utf8)
    }

    func add(_ name: String, _ number: Double?) {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        recent.append((now, name, number))
        if recent.count > Self.keep * 4 {   // the file grows with the run; it is started again from the last ones
            // The marks that say how the run stood stay, however old: without them a long run reads as one that never started.
            let cut = recent.dropLast(Self.keep), last = recent.suffix(Self.keep)
            let place = last.contains { Self.places.contains($0.1) } ? nil : cut.lastIndex { Self.places.contains($0.1) }
            recent = cut.indices.filter { cut[$0].1 == Self.launch || cut[$0].1 == Self.started || $0 == place }.map { cut[$0] } + last
            if let file, let head = try? Data(contentsOf: dir.appendingPathComponent("\(stem).steps")).split(separator: 10, maxSplits: 1).first {
                try? file.truncate(atOffset: 0)
                file.write(head + Data([10]))
                for (d, n, x) in recent { file.write(Self.line(d, n, x)) }
            }
            return
        }
        file?.write(Self.line(now, name, number))
    }

    func steps(_ now: Date = Date()) -> [CrashReport.Step] {
        lock.lock(); defer { lock.unlock() }
        return recent.suffix(Self.keep).map { .init(ago: Self.tenth(now.timeIntervalSince($0.0)), name: $0.1, number: $0.2) }
    }
    static func tenth(_ s: Double) -> Double { (max(s, 0) * 10).rounded() / 10 }

    // MARK: earlier runs

    struct Run {
        var stem: String, pid: Int, started: Date, build: String, version: String, system: String, anchor: String, marksStart = false
        var steps: [(Date, String, Double?)]
        var endedInFront: Bool { steps.last { $0.1 == "front" || $0.1 == "back" }?.1 == "front" }
        func before(_ end: Date) -> [CrashReport.Step] { steps.filter { $0.0 <= end.addingTimeInterval(1) }.suffix(Trail.keep).map { .init(ago: Trail.tenth(end.timeIntervalSince($0.0)), name: $0.1, number: $0.2) } }
    }

    func runs() -> [Run] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".steps") && $0 != "\(stem).steps" }.sorted()
        return names.compactMap { n in
            let s = String(n.dropLast(6)), parts = s.split(separator: "-")
            guard parts.count == 2, let ms = Double(parts[0]), let pid = Int(parts[1]),
                  let text = try? String(contentsOf: dir.appendingPathComponent(n), encoding: .utf8) else { return nil }
            var lines = text.split(separator: "\n", omittingEmptySubsequences: true).map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
            guard let head = lines.first, head.count >= 4 else { return nil }
            lines.removeFirst()
            let steps = lines.compactMap { l -> (Date, String, Double?)? in l.count == 3 ? Double(l[0]).map { (Date(timeIntervalSince1970: $0), l[1], Double(l[2])) } : nil }
            return Run(stem: s, pid: pid, started: Date(timeIntervalSince1970: ms / 1000), build: head[0], version: head[1], system: head[2], anchor: head[3], marksStart: head.count > 4 && head[4] == Self.started, steps: steps)
        }
    }

    /// What ended each run not settled yet: its own crash file, or nothing at all while it was in front. A run is
    /// settled once: `<stem>.done` marks it, and its steps stay for MetricKit, which can speak a day later.
    /// `only`: just the runs it picks, the rest being left for later.
    func settle(waiting: Double = 0, only: (@Sendable (Run) -> Bool)? = nil, _ ownerOnly: Bool, _ send: @escaping @Sendable (CrashReport) -> Void) {
        let work = { @Sendable [self] in
            let all = runs()
            for run in all where !exists(run.stem, "done") && only?(run) != false {
                let starting = Self.diedStarting(run)
                if starting { lock.lock(); told = true; lock.unlock() }
                if let r = Handler.read(run, in: self, ownerOnly) { send(r) }
                else if starting || (!Self.debug && Self.killed(run)) {
                    var r = CrashReport("ended")
                    let end = run.steps.last?.0 ?? run.started
                    r.version = run.version; r.build = run.build; r.os = run.system; r.device = CrashReport.model
                    r.front = !starting; r.up_s = Self.tenth(end.timeIntervalSince(run.started)); r.next_s = Self.tenth(CrashReport.launched.timeIntervalSince(end)); r.steps = run.before(end)
                    send(r)
                }
                settled(run.stem)
            }
            for run in all.dropLast(12) { for x in ["steps", "done", "crash", "images", "exception"] { try? FileManager.default.removeItem(at: url(run.stem, x)) } }
        }
        if waiting > 0 { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + waiting, execute: work) } else { work() }
    }

    /// Ended in front with nothing said. Not a new build taking its place or a device that restarted.
    static func killed(_ run: Run) -> Bool {
        run.endedInFront && run.build == (CrashReport.build ?? "") && run.anchor == String(Images.anchor)
    }

    /// Gone before the first turn of its main loop: whatever ended it, the app does not open. The build may have
    /// changed since, which is what a fix does. A trail with steps and no `launch` was cut by a build that did not keep
    /// its marks: a long run, not one that died starting.
    static func diedStarting(_ run: Run) -> Bool {
        run.marksStart && !run.steps.contains { $0.1 == started } && (run.steps.isEmpty || run.steps.contains { $0.1 == launch })
    }

    func url(_ stem: String, _ ext: String) -> URL { dir.appendingPathComponent("\(stem).\(ext)") }
    func exists(_ stem: String, _ ext: String) -> Bool { FileManager.default.fileExists(atPath: url(stem, ext).path) }
    func settled(_ stem: String) { FileManager.default.createFile(atPath: url(stem, "done").path, contents: nil) }
}

// MARK: - the binaries in this process

enum Images {
    struct Loaded { var name: String, path: String, uuid: String, base: UInt }

    /// Where the system's libraries sit until the device restarts, by one function of theirs.
    static let anchor: UInt = UInt(bitPattern: dlsym(UnsafeMutableRawPointer(bitPattern: -2), "abort"))

    static func loaded() -> [Loaded] {
        (0..<_dyld_image_count()).compactMap { i in
            guard let h = _dyld_get_image_header(i), let p = _dyld_get_image_name(i) else { return nil }
            let path = String(cString: p)
            return uuid(h).map { Loaded(name: (path as NSString).lastPathComponent, path: path, uuid: $0, base: UInt(bitPattern: h)) }
        }
    }

    private static func uuid(_ h: UnsafePointer<mach_header>) -> String? {
        let wide = h.pointee.magic == MH_MAGIC_64
        var at = UnsafeRawPointer(h) + (wide ? MemoryLayout<mach_header_64>.size : MemoryLayout<mach_header>.size)
        for _ in 0..<h.pointee.ncmds {
            let c = at.loadUnaligned(as: load_command.self)
            if c.cmd == LC_UUID { return UUID(uuid: at.loadUnaligned(as: uuid_command.self).uuid).uuidString }
            at += Int(c.cmdsize)
        }
        return nil
    }

    /// The nearest name the system still has for an address in one of its own libraries.
    static func name(_ address: UInt) -> String? {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let n = info.dli_sname, let s = info.dli_saddr else { return nil }
        let name = String(cString: n)
        return name.hasPrefix("<") ? nil : "\(name) + \(address - UInt(bitPattern: s))"
    }

    /// Names for the system's frames of the thread that matters, from this process: the same library, by its UUID.
    static func names(_ r: CrashReport) -> [String: String] {
        guard let images = r.images, let t = r.threads?.first(where: { $0.crashed == true }) ?? r.threads?.first else { return [:] }
        let mine = Dictionary(loaded().filter { !$0.path.hasPrefix(Bundle.main.bundlePath) }.map { ($0.uuid, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [String: String] = [:]
        for f in t.frames.prefix(200) {
            if let u = images[f[0]].uuid, let l = mine[u], let n = name(l.base + UInt(f[1])) { out["\(f[0]):\(f[1])"] = n }
        }
        return out
    }
}

// MARK: - a crash caught in the process (extensions; on the watch, exceptions only)

/// Writes the crashed thread's addresses as the process dies. In a signal handler nothing may allocate or lock, so
/// everything it touches is made at start: an open file and a buffer. It then lets the crash go on, so the system
/// still writes its own report. Not caught: the stack running out, a kill.
///
/// NEVER A SIGNAL HANDLER ON THE WATCH: there `sigaction` (and `signal`, which calls it) for a fatal signal is refused by
/// the kernel, and libc then crashes the app ("sigaction on fatal signals is not supported"). The simulator allows it.
enum Handler {
    static let signals: [Int32] = [SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGSYS, SIGTRAP]
    static let deepest = 200
    nonisolated(unsafe) static var fd: Int32 = -1
    nonisolated(unsafe) static var buffer: UnsafeMutablePointer<UInt64> = .allocate(capacity: 1)
    nonisolated(unsafe) static var pair: UnsafeMutablePointer<UInt64> = .allocate(capacity: 2)
    nonisolated(unsafe) static var trail: Trail?

    static func install(in t: Trail) {
        guard trail == nil else { return }
        trail = t
        // The app's own binaries and where they sit; the system's are found again at the next start.
        let own = Images.loaded().filter { $0.path.hasPrefix(Bundle.main.bundlePath) || $0.path == Bundle.main.executablePath }
        try? own.map { "\($0.name)\t\($0.uuid)\t\($0.base)" }.joined(separator: "\n").write(to: t.url(t.stem, "images"), atomically: true, encoding: .utf8)
        NSSetUncaughtExceptionHandler { e in
            // Called in the ordinary way, before the abort that follows, so this may allocate.
            guard let t = Handler.trail else { return }
            let said: [String: Any] = ["name": e.name.rawValue, "class": NSStringFromClass(type(of: e)), "message": e.reason ?? "",
                                       "frames": e.callStackReturnAddresses.map { $0.uint64Value }]
            try? JSONSerialization.data(withJSONObject: said).write(to: t.url(t.stem, "exception"))
        }
        #if !os(watchOS)
        buffer = .allocate(capacity: deepest + 8)
        buffer.initialize(repeating: 0, count: deepest + 8)
        pair.initialize(repeating: 0, count: 2)
        fd = Darwin.open(t.url(t.stem, "crash").path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        for s in signals {
            var a = sigaction()
            a.__sigaction_u.__sa_sigaction = { sig, info, context in Handler.caught(sig, info, context) }
            a.sa_flags = SA_SIGINFO
            sigaction(s, &a, nil)
        }
        #endif
    }

    #if !os(watchOS)
    static func caught(_ sig: Int32, _ info: UnsafeMutablePointer<__siginfo>?, _ context: UnsafeMutableRawPointer?) {
        let b = buffer
        var n = 0
        #if arch(arm64) || arch(arm64_32)
        if let c = context?.assumingMemoryBound(to: ucontext_t.self).pointee.uc_mcontext {
            let mask: UInt64 = 0x0000_000F_FFFF_FFFF
            b[4] = UInt64(c.pointee.__ss.__pc) & mask
            b[5] = UInt64(c.pointee.__ss.__lr) & mask
            n = 2
            var fp = UInt64(c.pointee.__ss.__fp) & mask
            while n < deepest, fp != 0, fp & 7 == 0 {
                var got: vm_size_t = 0
                guard vm_read_overwrite(mach_task_self_, vm_address_t(fp), 16, vm_address_t(UInt(bitPattern: pair)), &got) == KERN_SUCCESS, got == 16 else { break }
                let ret = pair[1] & mask, up = pair[0] & mask
                if ret == 0 { break }
                b[4 + n] = ret
                n += 1
                if up <= fp { break }   // an async function's frames are on the heap, where the order says nothing; the caller's end the walk
                fp = up
            }
        }
        #endif
        b[0] = 0x4352_4153_4831   // CRASH1
        b[1] = UInt64(UInt32(bitPattern: sig)); b[2] = UInt64(UInt32(bitPattern: info?.pointee.si_code ?? 0)); b[3] = UInt64(n)
        _ = Darwin.write(fd, b, (4 + n) * 8)
        signal(sig, SIG_DFL)
    }
    #endif

    static func read(_ run: Trail.Run, in t: Trail, _ ownerOnly: Bool) -> CrashReport? {
        var r = CrashReport("crash"), frames: [UInt64] = [], link = false
        let d = (try? Data(contentsOf: t.url(run.stem, "crash"))) ?? Data()
        let words = d.withUnsafeBytes { p in (0..<d.count / 8).map { p.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self) } }
        let caught = words.count >= 4 && words[0] == 0x4352_4153_4831
        if caught {
            r.signal = Int(words[1]); r.exception_code = Int(words[2])
            frames = Array(words.dropFirst(4).prefix(Int(words[3])))
            // The link register is the caller only until the function makes a call of its own. When it is not simply the next
            // frame again, the responder decides, from the functions the two are in (`link`).
            link = frames.count > 1
            if frames.count > 2, frames[1] == frames[2] { frames.remove(at: 1); link = false }
        }
        let thrown = t.url(run.stem, "exception")
        if let e = try? JSONSerialization.jsonObject(with: Data(contentsOf: thrown)) as? [String: Any] {
            r.exception = .init(name: e["name"] as? String, class: e["class"] as? String, message: ownerOnly ? e["message"] as? String : nil)
            if let f = e["frames"] as? [NSNumber], !f.isEmpty { frames = f.map(\.uint64Value); link = false }   // where it was thrown, not where it aborted
        } else if !caught { return nil }
        var bases = ((try? String(contentsOf: t.url(run.stem, "images"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { l -> Images.Loaded? in
            let p = l.split(separator: "\t").map(String.init)
            return p.count == 3 ? UInt(p[2]).map { .init(name: p[0], path: "", uuid: p[1], base: $0) } : nil
        }
        let own = Set(bases.map(\.uuid))
        // The system's libraries are where they were unless the device has restarted or changed its system.
        if run.anchor == String(Images.anchor) { bases += Images.loaded().filter { !$0.path.hasPrefix(Bundle.main.bundlePath) && !own.contains($0.uuid) } }
        bases.sort { $0.base < $1.base }
        var images: [CrashReport.Image] = [], index: [String: Int] = [:], out: [[Int]] = [], syms: [String: String] = [:]
        for a in frames {
            guard let l = bases.last(where: { UInt64($0.base) <= a }) else { continue }
            let i = index[l.uuid] ?? { index[l.uuid] = images.count; images.append(.init(name: l.name, uuid: l.uuid)); return images.count - 1 }()
            out.append([i, Int(a - UInt64(l.base))])
            if !own.contains(l.uuid), let n = Images.name(UInt(a)) { syms["\(i):\(Int(a - UInt64(l.base)))"] = n }
        }
        let end = (try? FileManager.default.attributesOfItem(atPath: (caught ? t.url(run.stem, "crash") : thrown).path)[.modificationDate] as? Date) ?? run.steps.last?.0 ?? run.started
        r.images = images; r.threads = [.init(crashed: true, link: link ? true : nil, frames: out)]; r.syms = syms.isEmpty ? nil : syms
        r.version = run.version; r.build = run.build; r.os = run.system; r.device = CrashReport.model
        r.up_s = Trail.tenth(end.timeIntervalSince(run.started)); r.front = run.endedInFront; r.steps = run.before(end)
        return r
    }
}

// MARK: - the system's own reports

extension CrashReport {
    private struct Tree: Decodable {
        struct Frame: Decodable { var binaryName: String?, binaryUUID: String?, offsetIntoBinaryTextSegment: Int?, sampleCount: Int?, subFrames: [Frame]? }
        struct Stack: Decodable { var threadAttributed: Bool?, callStackRootFrames: [Frame]? }
        var callStacks: [Stack], callStackPerThread: Bool?
    }

    /// MetricKit's call stack tree: every thread, each binary named once. In a crash each frame holds the one that
    /// called it. In a hang or a CPU report a frame can hold several, each with how often it was seen, so there a
    /// frame also says how deep it is and its count.
    mutating func take(tree json: Data) {
        guard let t = try? JSONDecoder().decode(Tree.self, from: json) else { return }   // reported all the same, with no threads
        var images: [Image] = [], index: [String: Int] = [:], left = 10_000
        let sampled = kind != "crash"
        threads = t.callStacks.map { s in
            var frames: [[Int]] = []
            var next = (s.callStackRootFrames ?? []).reversed().map { ($0, 0) }
            while let (f, depth) = next.popLast(), left > 0 {
                left -= 1
                let key = f.binaryUUID ?? f.binaryName ?? "?"
                let i = index[key] ?? { index[key] = images.count; images.append(.init(name: f.binaryName ?? "?", uuid: f.binaryUUID)); return images.count - 1 }()
                frames.append(sampled ? [i, f.offsetIntoBinaryTextSegment ?? 0, depth, f.sampleCount ?? 1] : [i, f.offsetIntoBinaryTextSegment ?? 0])
                next += (f.subFrames ?? []).reversed().map { ($0, depth + 1) }
            }
            return Stack(crashed: s.threadAttributed == true ? true : nil, frames: frames)
        }
        self.images = images
        let n = Images.names(self)
        syms = n.isEmpty ? nil : n
    }
}

#if os(iOS) && canImport(MetricKit)
final class Metrics: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = Metrics()
    private var send: (@Sendable (CrashReport) -> Void)?
    private var ownerOnly = false
    private let lock = NSLock()
    private var seen: [String] = []
    private var seenFile: URL { Trail.shared.dir.appendingPathComponent("seen.json") }

    func start(_ ownerOnly: Bool, _ send: @escaping @Sendable (CrashReport) -> Void) {
        self.ownerOnly = ownerOnly
        self.send = send
        seen = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: seenFile))) ?? []
        MXMetricManager.shared.add(self)
        didReceive(MXMetricManager.shared.pastDiagnosticPayloads)   // delivered before this launch subscribed
    }

    func didReceive(_ payloads: [MXMetricPayload]) {}

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            for d in p.crashDiagnostics ?? [] {
                var r = report("crash", d, d.callStackTree, p)
                r.signal = d.signal?.intValue; r.exception_type = d.exceptionType?.intValue; r.exception_code = d.exceptionCode?.intValue
                r.termination = d.terminationReason.flatMap { ownerOnly ? $0 : Self.codes($0) }
                r.vm_region = ownerOnly ? d.virtualMemoryRegionInfo : nil
                if #available(iOS 17.0, *), let e = d.exceptionReason {
                    r.exception = .init(name: e.exceptionName, class: e.className, message: ownerOnly ? e.composedMessage : nil)
                }
                pass(r, p)
            }
            for d in p.hangDiagnostics ?? [] {
                var r = report("hang", d, d.callStackTree, p)
                r.hang_ms = d.hangDuration.converted(to: .milliseconds).value
                pass(r, p)
            }
            for d in p.cpuExceptionDiagnostics ?? [] {
                var r = report("cpu", d, d.callStackTree, p)
                r.cpu_s = d.totalCPUTime.converted(to: .seconds).value; r.sampled_s = d.totalSampledTime.converted(to: .seconds).value
                pass(r, p)
            }
            for d in p.diskWriteExceptionDiagnostics ?? [] {
                var r = report("disk", d, d.callStackTree, p)
                r.written_mb = d.totalWritesCaused.converted(to: .megabytes).value
                pass(r, p)
            }
        }
    }

    /// The system's sentence about why it ended the app, as its codes and the privacy key it names.
    static func codes(_ s: String) -> String? {
        let parts = [#"Namespace \w+, Code \w+"#, #"NS\w+UsageDescription"#].compactMap { s.range(of: $0, options: .regularExpression).map { r in String(s[r]) } }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func report(_ kind: String, _ d: MXDiagnostic, _ tree: MXCallStackTree, _ p: MXDiagnosticPayload) -> CrashReport {
        var r = CrashReport(kind)
        r.version = d.applicationVersion; r.build = d.metaData.applicationBuildVersion; r.device = d.metaData.deviceType
        r.os = d.metaData.osVersion.range(of: #"\d+(\.\d+)+( \(\w+\))?"#, options: .regularExpression).map { "iOS " + d.metaData.osVersion[$0] }
        r.take(tree: tree.jsonRepresentation())
        // The steps of that very run, by its process id; one from before it is known has none.
        if #available(iOS 17.0, *) {
            r.low_power = d.metaData.lowPowerModeEnabled ? true : nil
            let pid = Int(d.metaData.pid), t = Trail.shared
            if pid == Int(getpid()) { r.steps = t.steps(min(p.timeStampEnd, Date())) }
            else if let run = t.runs().last(where: { $0.pid == pid && $0.started <= p.timeStampEnd }) {
                if kind == "crash" {
                    let end = run.steps.last?.0 ?? run.started
                    r.steps = run.before(end); r.up_s = Trail.tenth(end.timeIntervalSince(run.started)); r.front = run.endedInFront
                    t.settled(run.stem)
                } else { r.steps = run.before(p.timeStampEnd) }
            }
        }
        return r
    }

    /// The same report can be handed over twice, by the call and by the list of past ones.
    private func pass(_ r: CrashReport, _ p: MXDiagnosticPayload) {
        let key = "\(r.kind) \(Int(p.timeStampBegin.timeIntervalSince1970)) \(r.hang_ms ?? r.cpu_s ?? r.written_mb ?? 0) \(r.threads?.first { $0.crashed == true }?.frames.prefix(12).description.hashed ?? "")"
        lock.lock()
        let new = !seen.contains(key)
        if new { seen = (seen + [key]).suffix(200); try? JSONEncoder().encode(seen).write(to: seenFile) }
        lock.unlock()
        if new { send?(r) }
    }
}

private extension String {
    /// Stable between runs, which hashValue is not.
    var hashed: String { String(utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }, radix: 16) }
}
#endif
