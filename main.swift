import Foundation
import CoreServices

// MARK: - Config

struct Config: Codable {
    var token = ""
    var chatId: Int64 = 0
    var watch: [String]? = nil          // nil = home folder + all writable volumes
    var exclude: [String] = []          // absolute or ~/ paths
    var ignoreGitRepos = true
    var minSizeBytes: Int64 = 0
    var notifications: [String: NoticeSettings]? = nil   // by Kind; nil = defaults
}

let home = NSHomeDirectory()
let supportDir = home + "/Library/Application Support/MacNotify"
let configPath = supportDir + "/config.json"

func loadConfig() -> Config? {
    guard let d = FileManager.default.contents(atPath: configPath) else { return nil }
    return try? JSONDecoder().decode(Config.self, from: d)
}

func saveConfig(_ c: Config) throws {
    try FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try enc.encode(c)
    try writeAtomically(data, to: configPath, mode: 0o600)
}

/// The new file gets its permissions up front, so a token in it is never world-readable, and readers never see half a file.
func writeAtomically(_ data: Data, to path: String, mode: Int) throws {
    let tmp = path + ".\(getpid()).tmp"
    guard FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: mode]),
          rename(tmp, path) == 0 else { unlink(tmp); throw CocoaError(.fileWriteUnknown) }
}

func log(_ s: String) {
    FileHandle.standardError.write("\(ISO8601DateFormatter().string(from: Date())) \(s)\n".data(using: .utf8)!)
}

let debug = ProcessInfo.processInfo.environment["MN_DEBUG"] != nil

// MARK: - Telegram

struct Telegram {
    let token: String

    func call(_ method: String, _ body: [String: Any], timeout: TimeInterval = 30) -> (ok: Bool, code: Int, json: [String: Any]) {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/\(method)") else { return (false, 401, [:]) }
        var r = URLRequest(url: url, timeoutInterval: timeout)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let sem = DispatchSemaphore(value: 0)
        var out: (Bool, Int, [String: Any]) = (false, 0, [:])
        URLSession.shared.dataTask(with: r) { d, resp, _ in
            let j = d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            out = (j["ok"] as? Bool ?? false, (resp as? HTTPURLResponse)?.statusCode ?? 0, j)
            sem.signal()
        }.resume()
        sem.wait()
        return out
    }
}

final class Sender {
    let config: Config, dryRun: Bool
    let q = DispatchQueue(label: "sender")
    init(_ c: Config, dryRun: Bool) { config = c; self.dryRun = dryRun }

    func send(_ text: String) {
        if dryRun { print(text + "\n---"); fflush(stdout); return }
        q.async { [self] in
            let tg = Telegram(token: config.token)
            var delay: UInt32 = 5
            for _ in 0..<200 {   // keep retrying while offline
                let r = tg.call("sendMessage", ["chat_id": config.chatId, "text": text,
                                                "link_preview_options": ["is_disabled": true]])
                if r.ok { return }
                if (400..<500).contains(r.code) && r.code != 429 {
                    log("Telegram rejected message: \(r.code) \(r.json["description"] ?? "")"); return
                }
                let wait = ((r.json["parameters"] as? [String: Any])?["retry_after"] as? Int).map { UInt32($0) } ?? delay
                sleep(wait); delay = min(delay * 2, 300)
            }
            log("message dropped after retries")
        }
    }
}

// MARK: - File helpers

struct Info { var size: Int64; var ino: UInt64; var isDir: Bool; var mtime: Double }

func info(_ p: String) -> Info? {
    var s = stat()
    guard lstat(p, &s) == 0 else { return nil }
    let dir = (s.st_mode & S_IFMT) == S_IFDIR
    return Info(size: dir ? 0 : s.st_size, ino: s.st_ino, isDir: dir,
                mtime: Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9)
}
func parent(_ p: String) -> String {
    // Bridged strings are many times slower to compare and measure than native ones.
    var r = (p as NSString).deletingLastPathComponent
    r.makeContiguousUTF8()
    return r
}
func base(_ p: String) -> String { (p as NSString).lastPathComponent }

/// Pre-order walk. Return false from the visitor to skip a directory's contents.
func walk(_ root: String, _ visit: (String, Info) -> Bool) {
    guard let c = strdup(root) else { return }
    defer { free(c) }
    var argv: [UnsafeMutablePointer<CChar>?] = [c, nil]
    guard let f = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return }
    defer { fts_close(f) }
    while let e = fts_read(f) {
        let kind = Int32(e.pointee.fts_info)
        if kind == FTS_DP || kind == FTS_ERR || kind == FTS_NS || kind == FTS_DNR { continue }
        guard let s = e.pointee.fts_statp?.pointee else { continue }
        let dir = kind == FTS_D
        let i = Info(size: dir ? 0 : s.st_size, ino: s.st_ino, isDir: dir,
                     mtime: Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9)
        if !visit(String(cString: e.pointee.fts_path), i) && dir { fts_set(f, e, FTS_SKIP) }
    }
}

func writableVolumes() -> [String] {
    var buf: UnsafeMutablePointer<statfs>?
    let n = getmntinfo(&buf, MNT_NOWAIT)
    guard n > 0, let buf else { return [] }
    return (0..<Int(n)).compactMap { i in
        var fs = buf[i]
        let path = withUnsafeBytes(of: &fs.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        let bad = UInt32(MNT_RDONLY) | UInt32(MNT_DONTBROWSE)
        return path.hasPrefix("/Volumes/") && fs.f_flags & bad == 0 ? path : nil
    }.sorted()
}

// MARK: - Text

func sizeText(_ b: Int64) -> String {
    let u = ["Б", "КБ", "МБ", "ГБ", "ТБ"]
    var v = Double(b), i = 0
    while v >= 1000 && i < 4 { v /= 1000; i += 1 }
    let s = i == 0 || v >= 100 ? String(format: "%.0f", v) : String(format: "%.1f", v)
    return s.replacingOccurrences(of: ".", with: ",") + " " + u[i]
}
func plural(_ n: Int, _ a: String, _ b: String, _ c: String) -> String {
    let w = n % 10 == 1 && n % 100 != 11 ? a : (2...4).contains(n % 10) && !(12...14).contains(n % 100) ? b : c
    return "\(n) \(w)"
}
func pretty(_ p: String) -> String {
    if p == home { return "~" }
    if p.hasPrefix(home + "/") { return "~" + p.dropFirst(home.count) }
    if p.hasPrefix("/Volumes/") { return "💾 " + p.dropFirst(9) }
    return p
}

struct Item { var name: String; var isDir: Bool; var files: Int; var size: Int64?; var from: String?; var to: String?; var objects: Int? = nil }

/// Values for the placeholders of the files format.
func fileValues(_ title: String, _ items: [Item]) -> [String: String] {
    let files = items.reduce(0) { $0 + $1.files }
    let sizes = items.compactMap(\.size)
    let total = sizes.isEmpty && files > 0 ? "размер неизвестен" : sizeText(sizes.reduce(0, +))
    var list: [String] = []
    let limit = 10
    for i in items.sorted(by: { ($0.size ?? 0) > ($1.size ?? 0) }).prefix(limit) {
        var l = (i.isDir ? "📁 " : "📄 ") + i.name
        if items.count > 1 || i.isDir {
            let count = i.objects.map { plural($0, "объект", "объекта", "объектов") } ?? plural(i.files, "файл", "файла", "файлов")
            l += " — " + (i.isDir ? count + ", " : "") + (i.size.map(sizeText) ?? "размер неизвестен")
        }
        list.append(l)
    }
    if items.count > limit { list.append("…и ещё \(items.count - limit)") }
    func places(_ v: [String?]) -> String {
        let u = Array(Set(v.compactMap { $0 })).sorted()
        return u.prefix(3).map(pretty).joined(separator: ", ") + (u.count > 3 ? " и ещё \(u.count - 3)" : "")
    }
    let objects = items.reduce(0) { $0 + ($1.objects ?? $1.files) }
    let count = objects <= 1 ? "" : items.contains { $0.objects != nil }
        ? " (\(plural(objects, "объект", "объекта", "объектов")))" : " (\(plural(files, "файл", "файла", "файлов")))"
    return ["операция": title, "список": list.joined(separator: "\n"), "откуда": places(items.map(\.from)),
            "куда": places(items.map(\.to)), "размер": total + count]
}

// MARK: - Monitor

final class Monitor {
    struct Entry { var size: Int64; var ino: UInt64 }
    struct Created { var first: Double; var cloned: Bool }
    struct Group { var items: [String: Created] = [:]; var last = 0.0; var sig = ""; var sigSince = 0.0 }
    struct Gone { var size: Int64?; var isDir: Bool }
    struct Ren { var paths: [String] = []; var known: Set<String> = []; var last = 0.0; var sizes: [String: Int64] = [:]
                 var gone: Set<String> = []; var viaTemp = false; var isDir = false }

    let cfg: Config, sender: Sender, live: LiveConfig
    let q = DispatchQueue(label: "monitor")
    var roots: [String] = []
    var stream: FSEventStreamRef?
    var volumesSource: DispatchSourceFileSystemObject?
    var armed = false
    var index: [Int: Entry] = [:]
    var scanning = Set<String>()
    var groups: [String: Group] = [:]       // destination folder -> new items
    var removed: [String: Gone] = [:]
    var removedLast = 0.0
    var renames: [String: Ren] = [:]
    var gitCache: [String: String?] = [:]
    var ops: [Op] = []
    var subscriptions: [String: Any] = [:]
    var movedIn: [String: Double] = [:]      // recently moved here, so not part of a copy
    var reported: [(path: String, until: Double)] = []
    let excluded: [String]
    let quiet = 4.0
    let maxHold = 30.0      // an idle folder does not wait longer than this for the rest of its volume

    init(_ l: LiveConfig, _ s: Sender) {
        let c = l.current
        live = l; cfg = c; sender = s
        excluded = c.exclude.map { ($0 as NSString).expandingTildeInPath }
    }

    func now() -> Double { Date().timeIntervalSince1970 }

    // MARK: filters

    static let skipNames: Set<String> = ["node_modules", "__pycache__", "DerivedData", "Caches", "$RECYCLE.BIN", "System Volume Information"]
    static let skipExt: Set<String> = ["photoslibrary", "musiclibrary", "tvlibrary", "crdownload", "download", "part", "partial", "tmp", "backupbundle", "sparsebundle"]

    func inTrash(_ p: String) -> Bool { p.contains("/.Trash/") || p.contains("/.Trashes/") }

    func ignored(_ p: String) -> Bool {
        // The disk itself appearing or disappearing is not a file operation.
        if p == home || parent(p) == "/Volumes" { return true }
        var rel = Substring(p)
        if p.hasPrefix(home + "/") {
            rel = p.dropFirst(home.count + 1)
            if rel == "Library" { return true }
            if rel.hasPrefix("Library/") {
                if rel.hasPrefix("Library/Mobile Documents/com~apple~CloudDocs/") || rel.hasPrefix("Library/CloudStorage/") {
                    rel = rel.dropFirst(8)
                } else { return true }
            }
        }
        for e in excluded where p == e || p.hasPrefix(e + "/") { return true }
        for c in rel.split(separator: "/") {
            if c == ".Trash" || c == ".Trashes" { continue }
            if c.hasPrefix(".") || c.hasPrefix("~$") || c == "Icon\r" || Self.skipNames.contains(String(c)) { return true }
            if let d = c.lastIndex(of: "."), Self.skipExt.contains(c[c.index(after: d)...].lowercased()) { return true }
        }
        return false
    }

    /// Nearest enclosing git repository, if any.
    func gitRoot(_ dir: String) -> String? {
        if dir == "/" || dir == home || dir == "/Volumes" || dir.isEmpty { return nil }
        if let c = gitCache[dir] { return c }
        let r = access(dir + "/.git", F_OK) == 0 ? dir : gitRoot(parent(dir))
        gitCache[dir] = .some(r)
        return r
    }
    func inRepo(_ p: String) -> Bool { cfg.ignoreGitRepos && !inTrash(p) && gitRoot(parent(p)) != nil }

    // MARK: index (path hash -> size), needed to report the size of already deleted files

    func scan(_ root: String) {
        guard scanning.insert(root).inserted else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            var local: [Int: Entry] = [:]
            walk(root) { p, i in
                if p != root && self.ignored(p) {
                    // Library itself is ignored but holds the cloud folders.
                    return p == home + "/Library" || p == home + "/Library/Mobile Documents"
                        || p == home + "/Library/Mobile Documents/com~apple~CloudDocs" || p == home + "/Library/CloudStorage"
                }
                local[p.hashValue] = Entry(size: i.size, ino: i.ino)
                return !(self.cfg.ignoreGitRepos && i.isDir && access(p + "/.git", F_OK) == 0)
            }
            q.async {
                self.index.merge(local) { a, _ in a }
                self.scanning.remove(root)
                log("indexed \(root): \(local.count) items")
            }
        }
    }

    // MARK: events

    func start() {
        q.sync { refreshRoots() }
        // Mounting or ejecting a disk changes /Volumes.
        let fd = open("/Volumes", O_EVTONLY)
        guard cfg.watch == nil, fd >= 0 else { return }
        let v = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: q)
        v.setEventHandler { [self] in q.asyncAfter(deadline: .now() + 2) { self.refreshRoots() } }
        v.resume(); volumesSource = v
    }

    /// Ticks once a second only while something is waiting to be reported; otherwise the process sleeps.
    func arm() {
        if armed { return }
        armed = true
        q.asyncAfter(deadline: .now() + (ops.contains { $0.ended == nil } ? 3 : 1)) { [self] in
            armed = false
            tick()
            if renames.isEmpty && groups.isEmpty && removed.isEmpty && ops.isEmpty {
                gitCache.removeAll()
                let old = Array(subscriptions.values)
                subscriptions = [:]
                if !old.isEmpty { DispatchQueue.main.async { old.forEach(Progress.removeSubscriber) } }
            } else { pruneSubscriptions(); arm() }
        }
    }

    /// With constant background writes the queue never empties, so drop what is no longer needed along the way.
    func pruneSubscriptions() {
        if gitCache.count > 5000 { gitCache.removeAll() }
        if subscriptions.isEmpty { return }
        var needed = Set<String>()
        for dir in groups.keys {
            var d = dir
            while d.utf8.count > 1 && needed.insert(d).inserted { d = parent(d) }
        }
        needed.formUnion(ops.map(\.via))
        // NSNull = the subscription is still being set up.
        let old = subscriptions.filter { !needed.contains($0.key) && !($0.value is NSNull) }
        if old.isEmpty { return }
        for d in old.keys { subscriptions[d] = nil }
        DispatchQueue.main.async { old.values.forEach(Progress.removeSubscriber) }
    }

    func refreshRoots() {
        let want = cfg.watch?.map { ($0 as NSString).expandingTildeInPath } ?? [home] + writableVolumes()
        if want == roots { return }
        let added = want.filter { !roots.contains($0) }
        roots = want
        if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, ptr, n, paths, flags, _ in
            let me = Unmanaged<Monitor>.fromOpaque(ptr!).takeUnretainedValue()
            let arr = unsafeBitCast(paths, to: NSArray.self)
            for i in 0..<n {
                guard let d = arr[i] as? NSDictionary, var p = d["path"] as? String else { continue }
                p.makeContiguousUTF8()
                me.handle(p, Int(flags[i]), (d["fileID"] as? NSNumber)?.uint64Value ?? 0)
            }
        }
        let f = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagUseExtendedData | kFSEventStreamCreateFlagNoDefer
        guard let s = FSEventStreamCreate(nil, cb, &ctx, want as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, UInt32(f))
        else { log("cannot create event stream"); exit(1) }
        FSEventStreamSetDispatchQueue(s, q)
        FSEventStreamStart(s)
        stream = s
        log("watching \(want)")
        added.forEach(scan)
    }

    func volume(_ p: String) -> String { roots.filter { p.hasPrefix($0 + "/") }.max { $0.utf8.count < $1.utf8.count } ?? "" }

    func handle(_ p: String, _ fl: Int, _ fid: UInt64) {
        if debug { log("ev \(String(fl, radix: 16)) \(fid) \(p)") }
        if fl & (kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsDir) == 0 { return }
        if ignored(p) {
            // Hidden temp file renamed to its final name (ditto, rsync): remember it, the final name is a new file.
            if fl & kFSEventStreamEventFlagItemRenamed != 0 && !ignored(parent(p)) {
                let key = "\(volume(p))#\(fid)"
                renames[key, default: Ren()].viaTemp = true
                renames[key]!.last = now()
                arm()
            }
            return
        }
        arm()
        let t = now(), h = p.hashValue, st = info(p), old = index[h]
        let isDir = fl & kFSEventStreamEventFlagItemIsDir != 0

        if fl & kFSEventStreamEventFlagItemRenamed != 0 {
            let key = "\(volume(p))#\(fid)"
            var r = renames[key] ?? Ren()
            r.paths.removeAll { $0 == p }
            r.paths.append(p); r.last = t
            if let old { r.known.insert(p); r.sizes[p] = old.size }
            if st == nil && fl & kFSEventStreamEventFlagItemRemoved != 0 { r.gone.insert(p) }
            r.isDir = isDir
            renames[key] = r
            if st == nil { index[h] = nil; return }
        }
        guard let st else {
            if fl & kFSEventStreamEventFlagItemRemoved != 0 {
                index[h] = nil
                groups[parent(p)]?.items[p] = nil
                if inRepo(p) { return }
                // Unknown to a complete index = short-lived temp file.
                if old != nil || !scanning.isEmpty { removed[p] = Gone(size: old?.size, isDir: isDir); removedLast = t }
            }
            return
        }
        let isCreated = fl & kFSEventStreamEventFlagItemCreated != 0
        let isCloned = fl & kFSEventStreamEventFlagItemCloned != 0
        // The first event of a clone can come without the Created flag; the clone source has the flag too, but is indexed.
        if isCloned && !isCreated && old == nil && !scanning.isEmpty { return }
        if (isCreated || (isCloned && old == nil)) && fl & kFSEventStreamEventFlagItemRenamed == 0
            && (old == nil || old!.ino != st.ino) && !inTrash(p) {
            addCreated(p, t, cloned: isCloned)
        } else if groups[parent(p)]?.items[p] != nil {
            groups[parent(p)]!.last = t
            if fl & kFSEventStreamEventFlagItemCloned != 0 { groups[parent(p)]!.items[p]!.cloned = true }
        }
        index[h] = Entry(size: st.size, ino: st.ino)
    }

    // MARK: Finder operations
    // Finder publishes one Progress per copied item, for the whole time its copy window is open.

    final class Op {
        let progress: Progress, via: String
        var ended: Double?, bytes: Int64 = 0, objects = 0, complete = false
        init(_ p: Progress, via d: String) { progress = p; via = d }
        var path: String? {
            // For progress published by another app the typed properties stay nil until its next update, userInfo does not.
            guard let p = ((progress.userInfo[ProgressUserInfoKey("NSProgressFileURLKey")] as? URL) ?? progress.fileURL)?.path else { return nil }
            return p.hasPrefix("/tmp/") || p.hasPrefix("/var/") ? "/private" + p : p
        }
        /// Browsers and AirDrop publish progress too; those are not copies.
        var isCopy: Bool {
            guard let k = (progress.userInfo[ProgressUserInfoKey("NSProgressFileOperationKindKey")] as? String)
                .map(Progress.FileOperationKind.init(rawValue:)) ?? progress.fileOperationKind else { return true }
            return ![.downloading, .receiving, .uploading, .decompressingAfterDownloading].contains(k)
        }
        func number(_ k: String) -> Int64 { (progress.userInfo[ProgressUserInfoKey(k)] as? NSNumber)?.int64Value ?? 0 }
        func finish(_ t: Double) {
            bytes = max(0, number("NSProgressByteCompletedCountKey"))
            objects = Int(max(0, number("VisibleFileSystemItemsCompleted")))
            complete = progress.isFinished && !progress.isCancelled
            ended = t
        }
    }

    func subscribe(_ created: String) {
        if ops.contains(where: { o in o.path.map { created == $0 || created.hasPrefix($0 + "/") } ?? false }) { return }
        let top = volume(created)
        var dir = parent(created)
        while dir.utf8.count >= top.utf8.count && dir.utf8.count > 1 {
            if subscriptions[dir] == nil {
                let d = dir
                subscriptions[d] = NSNull()
                DispatchQueue.main.async { [unowned self] in
                    let sub = Progress.addSubscriber(forFileURL: URL(fileURLWithPath: d)) { pr in
                        self.q.async {
                            if self.ops.contains(where: { $0.progress === pr }) { return }
                            self.ops.append(Op(pr, via: d)); self.arm()
                            log("copy window opened: \(self.ops.count) active")
                            if debug { log("op + via \(d) url=\(pr.fileURL?.path ?? "nil") kind=\(pr.fileOperationKind?.rawValue ?? "nil")") }
                        }
                        return {
                            self.q.async {
                                if debug { log("op - via \(d) url=\(pr.fileURL?.path ?? "nil") known=\(self.ops.contains { $0.progress === pr }) fin=\(pr.isFinished)") }
                                // The final counters arrive together with the end of the operation.
                                self.ops.first { $0.progress === pr && $0.ended == nil }?.finish(self.now())
                                self.arm()
                            }
                        }
                    }
                    q.async { self.subscriptions[d] = sub }
                }
            }
            dir = parent(dir)
        }
    }

    /// True while a Finder window is still copying into this folder or its parents.
    func finderBusy(_ dir: String) -> Bool {
        ops.contains { o in
            guard o.isCopy else { return false }
            // Location not known yet: hold everything around the folder where the window was found.
            guard let p = o.path else { return dir == o.via || dir.hasPrefix(o.via + "/") }
            return dir == parent(p) || dir == p || dir.hasPrefix(p + "/")
        }
    }

    func flushOps(_ t: Double) {
        reported.removeAll { $0.until < t }
        movedIn = movedIn.filter { $0.value > t }
        if debug { log("tick ops=\(ops.map { "\($0.path ?? "nil") copy=\($0.isCopy) ended=\($0.ended != nil)" }) groups=\(groups.keys.sorted()) subs=\(subscriptions.count)") }
        ops.removeAll { $0.ended != nil && (!$0.isCopy || $0.path == nil) }
        for (dir, list) in Dictionary(grouping: ops.filter { $0.isCopy && $0.path != nil }, by: { parent($0.path!) }) {
            if list.contains(where: { $0.ended == nil }) || t - list.map({ $0.ended! }).max()! < 15 { continue }
            ops.removeAll { o in list.contains { $0 === o } }
            let gone = removedRoots()
            var copied: [Item] = [], moved: [Item] = [], partial: [Item] = []
            // The same operation is delivered once per subscribed folder.
            var unique: [String: Op] = [:]
            for o in list where unique[o.path!].map({ $0.bytes < o.bytes || (!$0.complete && o.complete) }) ?? true { unique[o.path!] = o }
            for (p, o) in unique {
                for g in groups.keys {
                    groups[g]!.items = groups[g]!.items.filter { $0.key != p && !$0.key.hasPrefix(p + "/") }
                    if groups[g]!.items.isEmpty { groups[g] = nil }
                }
                reported.append((p, t + 30))
                if ignored(p) || inTrash(p) || (o.bytes == 0 && o.objects == 0) { continue }
                var i = Item(name: base(p), isDir: info(p)?.isDir ?? false, files: 1, size: o.bytes, from: nil, to: dir, objects: max(1, o.objects))
                if !o.complete { partial.append(i); continue }
                // Hidden files are not indexed, so the deleted source may look slightly smaller.
                if let r = gone.first(where: { base($0.path) == i.name && parent($0.path) != dir
                    && ($0.item.size.map { $0 <= o.bytes && Double($0) >= Double(o.bytes) * 0.9 } ?? true) }) {
                    i.from = parent(r.path); moved.append(i)
                    removed = removed.filter { $0.key != r.path && !$0.key.hasPrefix(r.path + "/") }
                } else { copied.append(i) }
            }
            // Items that finished before we subscribed belong to the same window.
            if let g = groups[dir], !copied.isEmpty {
                for (p, c) in g.items {
                    guard let st = info(p), c.cloned || st.isDir || st.mtime < c.first - 2 else { continue }
                    let m = measure(p)
                    if gone.contains(where: { base($0.path) == base(p) }) { continue }
                    copied.append(Item(name: base(p), isDir: st.isDir, files: m.files, size: m.size, from: nil, to: dir))
                    groups[dir]!.items[p] = nil
                    reported.append((p, t + 30))
                }
                if groups[dir]!.items.isEmpty { groups[dir] = nil }
            }
            emit("📋 Скопировано", copied)
            emit("📦 Перемещено", moved)
            emit("⚠️ Копирование прервано, успело скопироваться", partial)
        }
    }

    func addCreated(_ p: String, _ t: Double, cloned: Bool) {
        if reported.contains(where: { p == $0.path || p.hasPrefix($0.path + "/") }) { return }
        let root = cfg.ignoreGitRepos ? gitRoot(parent(p)) : nil
        // A repo that is itself being copied right now is still reported.
        if let root, groups[parent(root)]?.items[root] == nil { return }
        removed[p] = nil
        var g = groups[parent(p)] ?? Group()
        g.items[p] = Created(first: g.items[p]?.first ?? t, cloned: cloned || g.items[p]?.cloned == true)
        g.last = t
        groups[parent(p)] = g
        subscribe(p)
    }

    // MARK: reporting

    func measure(_ root: String, moveFrom: String? = nil) -> (files: Int, size: Int64) {
        var n = 0, s: Int64 = 0
        walk(root) { p, i in
            if p != root && self.ignored(p) { return false }
            self.index[p.hashValue] = Entry(size: i.size, ino: i.ino)
            if let m = moveFrom { self.index[(m + p.dropFirst(root.count)).hashValue] = nil }
            if !i.isDir { n += 1; s += i.size }
            return true
        }
        return (n, s)
    }

    func emit(_ title: String, _ items: [Item]) {
        let bytes = items.compactMap(\.size).reduce(0, +)
        if items.isEmpty || (cfg.minSizeBytes > 0 && bytes < cfg.minSizeBytes) { return }
        let c = live.current
        let text = render(c.format(.files), fileValues(title, items))
        if !c.isOn(.files) || text.isEmpty { return }
        log("sent: \(title), items: \(items.count), windows open: \(ops.filter { $0.ended == nil }.count)")
        sender.send(text)
    }

    func tick() {
        let t = now()
        flushOps(t)
        flushRenames(t)
        flushCreated(t)
        if !removed.isEmpty && t - removedLast > quiet + 3 { flushRemoved() }
    }

    func flushRenames(_ t: Double) {
        guard let last = renames.values.map(\.last).max(), t - last > 2 else { return }
        let batch = renames; renames = [:]
        var pairs: [(String?, String?, Int64?)] = []
        var lostSrc: [(String, Int64?)] = [], lostDst: [String] = []
        for r in batch.values {
            let dst = r.paths.last { info($0) != nil }
            let src = r.paths.first { $0 != dst && info($0) == nil }
            if let src, let dst { pairs.append((src, dst, nil)) }
            else if let src, r.gone.contains(src) {
                // Renamed a moment ago, then deleted: macOS merges both flags into one event.
                if r.known.contains(src) && !inRepo(src) { removed[src] = Gone(size: r.sizes[src], isDir: r.isDir); removedLast = t }
            }
            else if let dst, r.viaTemp { if !r.known.contains(dst) { addCreated(dst, r.last, cloned: false) } }
            else if let src { if r.known.contains(src) { lostSrc.append((src, r.sizes[src])) } }
            else if let dst, !r.known.contains(dst) { lostDst.append(dst) }
        }
        // File systems without stable file ids: pair by name.
        for (s, size) in lostSrc {
            if let i = lostDst.firstIndex(where: { base($0) == base(s) && volume($0) == volume(s) }) {
                pairs.append((s, lostDst.remove(at: i), nil))
            } else { pairs.append((s, nil, size)) }
        }
        // Moved in from an unwatched place; fresh mtime means an app saved the file.
        for d in lostDst where (info(d)?.mtime ?? t) < t - 60 && !inRepo(d) { pairs.append((nil, d, nil)) }

        var moved: [Item] = [], restored: [Item] = []
        let tops = Set(pairs.compactMap { $0.0 })
        for (s, d, size) in pairs {
            if let s, tops.contains(parent(s)) { continue }
            guard let d else {
                if inRepo(s!) { continue }
                moved.append(Item(name: base(s!), isDir: false, files: 1, size: size, from: parent(s!), to: "вне отслеживаемых папок"))
                continue
            }
            movedIn[d] = now() + 60
            let m = measure(d, moveFrom: s)
            if let s {
                if parent(s) == parent(d) { continue }                       // plain rename
                if cfg.ignoreGitRepos, !inTrash(d), let a = gitRoot(parent(s)), a == gitRoot(parent(d)) { continue }
            }
            let it = Item(name: base(s ?? d), isDir: info(d)?.isDir ?? false, files: m.files, size: m.size,
                          from: s.map(parent), to: parent(d))
            if inTrash(d) { continue }                                       // deletions are not reported
            if let s, inTrash(s) { var x = it; x.from = nil; restored.append(x) }
            else { moved.append(it) }
        }
        emit("📦 Перемещено", moved)
        emit("♻️ Восстановлено из Корзины", restored)
    }

    func flushCreated(_ t: Double) {
        // Items inside a folder that is being copied belong to that folder's group.
        for dir in groups.keys.sorted(by: { $0.utf8.count > $1.utf8.count }) {
            guard let g = groups[dir] else { continue }
            var a = dir
            while a.utf8.count > 1 && groups[parent(a)]?.items[a] == nil { a = parent(a) }
            guard a.utf8.count > 1 else { continue }
            let up = parent(a)
            groups[up]!.last = max(groups[up]!.last, g.last)
            if g.items.values.contains(where: \.cloned) { groups[up]!.items[a]!.cloned = true }
            groups[dir] = nil
        }
        // One operation can fill many folders: wait until the whole volume is quiet and report them together,
        // but not forever: a background app may never stop writing.
        let busy = Set(groups.filter { t - $0.value.last < quiet }.map { volume($0.key + "/") })
        var moved: [Item] = []
        for (dir, g0) in groups where !finderBusy(dir) && (t - g0.last > maxHold || !busy.contains(volume(dir + "/"))) {
            var g = g0
            if g.items.isEmpty { groups[dir] = nil; continue }
            var items: [Item] = [], sig = "", fresh = false
            for (p, c) in g.items {
                guard info(p) != nil else { continue }
                var n = 0, size: Int64 = 0, oldFiles = 0, isDir = false
                walk(p) { q, i in
                    if q == p { isDir = i.isDir } else if self.ignored(q) || self.movedIn[q] != nil { return false }
                    self.index[q.hashValue] = Entry(size: i.size, ino: i.ino)
                    if i.isDir { return true }
                    n += 1; size += i.size
                    // Copying restores the original mtime at the very end; until then it is "now".
                    if c.cloned || i.mtime < c.first - 2 { oldFiles += 1 } else { fresh = true }
                    return true
                }
                sig += "\(p)|\(n)|\(size)|\(oldFiles);"
                if oldFiles > 0 { items.append(Item(name: base(p), isDir: isDir, files: n, size: size, from: nil, to: dir)) }
            }
            // Dictionary order is stable while the group is unchanged.
            if sig != g.sig { g.sig = sig; g.sigSince = t; groups[dir] = g; continue }
            if t - g.sigSince < (fresh ? 15 : 2) { continue }
            groups[dir] = nil

            // Copies without a Finder window are made by apps in the background and are not reported.
            // Moving between volumes = copy, then delete the source.
            let gone = removedRoots()
            for var i in items {
                if let r = gone.first(where: { base($0.path) == i.name && $0.item.size == i.size && $0.item.files == i.files && parent($0.path) != dir }) {
                    i.from = parent(r.path); moved.append(i)
                    removed = removed.filter { $0.key != r.path && !$0.key.hasPrefix(r.path + "/") }
                }
            }
        }
        emit("📦 Перемещено", moved)
    }

    func removedRoots() -> [(path: String, item: Item)] {
        var acc: [String: Item] = [:]
        for (p, g) in removed {
            var top = p
            while removed[parent(top)] != nil { top = parent(top) }
            var i = acc[top] ?? Item(name: base(top), isDir: removed[top]!.isDir, files: 0, size: nil, from: parent(top), to: nil)
            if !g.isDir { i.files += 1; if let s = g.size { i.size = (i.size ?? 0) + s } }
            acc[top] = i
        }
        return acc.map { ($0.key, $0.value) }
    }

    func onEjectedDisk(_ p: String) -> Bool {
        let c = p.split(separator: "/", maxSplits: 2)
        return c.count > 1 && c[0] == "Volumes" && info("/Volumes/" + c[1]) == nil
    }

    // Deletions are not reported; they are tracked only to recognize moves between volumes.
    func flushRemoved() {
        // A re-created path means the file was replaced, not deleted.
        // Files of an ejected disk are not deleted either.
        removed = removed.filter { info($0.key) == nil && !onEjectedDisk($0.key) }
        // Hold back sources of a move that is still in progress.
        let pending = Set(groups.values.flatMap { $0.items.keys.map(base) } + ops.compactMap { $0.path.map(base) })
        let held = removedRoots().filter { pending.contains(base($0.path)) }.map(\.path)
        removed = removed.filter { r in held.contains { r.key == $0 || r.key.hasPrefix($0 + "/") } }
    }
}

// MARK: - Commands

func setup() -> Never {
    print("1. В Telegram откройте @BotFather → /newbot и скопируйте токен.")
    guard let raw = getpass("2. Вставьте токен (ввод скрыт): ") else { exit(1) }
    let token = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
    let tg = Telegram(token: token)
    let me = tg.call("getMe", [:])
    guard me.ok, let name = (me.json["result"] as? [String: Any])?["username"] as? String else {
        print("Токен не принят: \(me.json["description"] ?? "нет связи с Telegram")"); exit(1)
    }
    print("3. Напишите боту любое сообщение: https://t.me/\(name)")
    let deadline = Date().addingTimeInterval(300)
    var offset = 0
    while Date() < deadline {
        let r = tg.call("getUpdates", ["timeout": 20, "offset": offset], timeout: 40)
        if !r.ok && r.code != 0 { print("Ошибка: \(r.json["description"] ?? "\(r.code)")"); exit(1) }
        if !r.ok { sleep(2) }
        for u in r.json["result"] as? [[String: Any]] ?? [] {
            offset = (u["update_id"] as? Int ?? 0) + 1
            guard let chat = (u["message"] as? [String: Any])?["chat"] as? [String: Any],
                  let id = (chat["id"] as? NSNumber)?.int64Value else { continue }
            let who = [chat["first_name"], chat["username"].map { "@\($0)" }, chat["title"]].compactMap { $0 as? String }.joined(separator: " ")
            print("Отправлять уведомления в чат «\(who)»? [y/n] ", terminator: ""); fflush(stdout)
            guard let a = readLine()?.lowercased(), a.hasPrefix("y") || a.hasPrefix("д") else { continue }
            var c = loadConfig() ?? Config()
            c.token = token; c.chatId = id
            do { try saveConfig(c) } catch { print("Не удалось сохранить настройки: \(error)"); exit(1) }
            let s = tg.call("sendMessage", ["chat_id": id, "text": "✅ Уведомления о файлах подключены"])
            print(s.ok ? "Готово, проверьте Telegram." : "Сообщение не отправилось: \(s.json["description"] ?? "")")
            exit(s.ok ? 0 : 1)
        }
    }
    print("Сообщение боту не пришло за 5 минут."); exit(1)
}

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let dry = args.contains("--dry-run")
switch args.dropFirst().first {
case "setup": setup()
case "check-access": exit(hasDiskAccess() ? 0 : 1)
case "claude-hook": Claude.hook(dryRun: dry); exit(0)
case "claude-remove":
    var off = Config()
    for k in Kind.allCases { off.update(k) { $0.enabled = false } }
    do { try Claude.sync(off); exit(0) } catch { print(error.localizedDescription); exit(1) }
default: break
}

if dry {
    var c = Config()
    c.watch = Array(args.drop { $0 != "--dry-run" }.dropFirst())
    let monitor = Monitor(LiveConfig(c), Sender(c, dryRun: true))
    monitor.start()
    withExtendedLifetime(monitor) { RunLoop.main.run() }
}

// Opened from Finder, or reopened by macOS after a permission change: leave the work to the launchd job,
// a second copy would send every message twice.
if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"]?.hasPrefix("application.") == true {
    startLaunchdJob()
    exit(0)
}

let config = loadConfig() ?? Config()
guard !config.token.isEmpty, config.chatId != 0 else { log("not configured, run: MacNotify setup"); exit(1) }
do { try Claude.sync(config) } catch { log("Claude hooks: \(error.localizedDescription)") }

let live = LiveConfig(config)
let monitor = Monitor(live, Sender(config, dryRun: false))
// Without Full Disk Access ~/.Trash is unreadable.
let diskAccess = hasDiskAccess()
if diskAccess { monitor.start() } else { log("no Full Disk Access"); restartWhenDiskAccessIsGranted() }
runApp(live, diskAccess: diskAccess)
