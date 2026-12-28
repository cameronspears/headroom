import CryptoKit
import Darwin
import Foundation

/// Keeps the disk from filling up while many agents each work in their own copy of a repo.
///
/// Three jobs, none of which deletes anything a person made:
/// - `share`: files that are byte-for-byte the same get stored once (APFS clones). Each keeps its own path,
///   dates and permissions; if one is edited later, macOS quietly gives it its own copy again.
/// - `adopt`: a new agent worktree gets `node_modules` as a clone of the main checkout's, so it starts at about 0 bytes.
/// - `trim`: package caches are pruned with each tool's own command.
///
/// It runs in its own short-lived process (`headroom disk keep`, started by launchd), never inside the
/// memory watcher, so nothing here can stall or crash that.
public enum Disk {
    // MARK: - Settings and saved results

    public struct Config: Codable {
        /// Folders to look after. Each is a repo, or a folder of repos.
        public var roots: [String] = [NSHomeDirectory() + "/Projects"]
        /// Smaller files aren't worth a clone: a clone saves at most the file's own size.
        public var minBytes: Int64 = 64 << 10
        /// Files changed more recently than this are left alone: someone may still be writing them.
        public var quietHours: Double = 24

        public init() {}
        /// Any setting left out keeps its default. Every key used to be required, so `{"roots": ["/x"]}` written by hand
        /// was rejected whole, the defaults were used instead, and the next `disk watch` saved over the folders you'd set.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Config()
            roots = try c.decodeIfPresent([String].self, forKey: .roots) ?? d.roots
            minBytes = try c.decodeIfPresent(Int64.self, forKey: .minBytes) ?? d.minBytes
            quietHours = try c.decodeIfPresent(Double.self, forKey: .quietHours) ?? d.quietHours
        }

        /// The roots to walk: each once, and none that sits inside another. A folder inside one already watched was
        /// walked twice, and each file counted as sharing storage with itself.
        var distinctRoots: [String] {
            // The real path: a root that is a symlink was walked as a link (0 files), and `~/projects` beside
            // `~/Projects/app` on a case-blind disk was walked twice.
            let clean = Array(Set(roots.map { r -> String in
                let std = URL(fileURLWithPath: r).standardizedFileURL.path
                guard let real = realpath(std, nil) else { return std }
                defer { free(real) }
                return String(cString: real)
            })).sorted()
            return clean.filter { r in !clean.contains { $0 != r && r.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") } }
        }
    }

    public struct RepoUse: Codable {
        public var name: String
        public var worktrees = 0
        /// What its files would take if every one were stored separately.
        public var bytes: UInt64 = 0
        /// How much of that sharing saves.
        public var shared: UInt64 = 0
    }

    public struct State: Codable {
        public var lastShare: Date?
        public var lastTrim: Date?
        public var seconds: Double = 0
        public var filesSeen = 0
        /// Bytes that identical files are saving right now by being stored once.
        public var sharedBytes: UInt64 = 0
        public var sharedFiles = 0
        public var lastNewlyShared = 0
        public var lastFreed: UInt64 = 0
        public var totalFreed: UInt64 = 0
        public var adopted = 0
        public var trimFreed: UInt64 = 0
        public var repos: [RepoUse] = []
        public var unreadable: [String] = []

        public init() {}
        /// Anything missing keeps its default: a field added by a newer Headroom rejected the whole file, which forgot
        /// when caches were last trimmed and trimmed them again.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func get<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)).flatMap { $0 } ?? d }
            lastShare = get(.lastShare, nil); lastTrim = get(.lastTrim, nil)
            seconds = get(.seconds, 0); filesSeen = get(.filesSeen, 0)
            sharedBytes = get(.sharedBytes, 0); sharedFiles = get(.sharedFiles, 0)
            lastNewlyShared = get(.lastNewlyShared, 0); lastFreed = get(.lastFreed, 0); totalFreed = get(.totalFreed, 0)
            adopted = get(.adopted, 0); trimFreed = get(.trimFreed, 0)
            repos = get(.repos, []); unreadable = get(.unreadable, [])
        }
    }

    static var configURL: URL { Governor.stateDir.appendingPathComponent("disk.json") }
    static var stateURL: URL { Governor.stateDir.appendingPathComponent("disk-state.json") }
    static var hashesURL: URL { Governor.stateDir.appendingPathComponent("disk-hashes.tsv") }

    public static func config() -> Config {
        (try? JSONDecoder().decode(Config.self, from: Data(contentsOf: configURL))) ?? Config()
    }
    /// False when disk.json exists but can't be read as settings: saving then would replace the folders in it.
    public static var configReadable: Bool {
        guard let data = FileManager.default.contents(atPath: configURL.path) else { return !FileManager.default.fileExists(atPath: configURL.path) }
        return (try? JSONDecoder().decode(Config.self, from: data)) != nil
    }
    public static func save(_ c: Config) {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? enc.encode(c).write(to: configURL, options: .atomic)
    }
    public static func state() -> State {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(State.self, from: Data(contentsOf: stateURL))) ?? State()
    }
    static func save(_ s: State) {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        try? enc.encode(s).write(to: stateURL, options: .atomic)
    }

    public static func log(_ text: String) { Governor.appendLog("Disk: " + text) }

    /// Free and total bytes on the volume that holds the home folder.
    public static func space() -> (free: UInt64, total: UInt64) {
        let (free, total) = FastPath.disk()
        // Tests only: pretend this much is free, to prove the nearly-full warning without filling a disk.
        // Never more than the disk holds: "used" is total minus free, and a bigger "free" made that subtraction crash.
        if !Governor.isRealApp, let mb = ProcessInfo.processInfo.environment["HEADROOM_TEST_DISK_FREE_MB"].flatMap({ UInt64($0) }) { return (min(mb << 20, total), total) }
        return (free, total)
    }

    /// Only one disk job at a time. Returns nil if another is running.
    static func lock() -> Int32? {
        // Not passed on to programs a disk job starts: trim runs your login shell, and an agent it starts (gpg-agent,
        // ssh-agent) would hold the lock until logout, refusing every disk job.
        let fd = open(Governor.stateDir.appendingPathComponent("disk.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return nil }
        return fd
    }

    // MARK: - Share identical files

    struct Entry {
        let path: String
        let size: Int64
        let ino: UInt64
        let dev: Int32
        let mtime: timespec
        /// Changes with any write or change of permissions, flags or attributes, even one that puts mtime back.
        let ctime: timespec
        let repo: Int
    }

    private struct SizeKey: Hashable { let dev: Int32; let size: Int64 }
    static let tempPrefix = ".headroom-clone-"

    /// Walks the roots. Returns files worth sharing, plus what each repo holds.
    static func scan(_ cfg: Config, state: inout State, apply: Bool = true) -> [Entry] {
        var entries: [Entry] = []
        var repos: [RepoUse] = []
        var unreadable: [String] = []
        // Clamped: a huge or broken value in a hand-edited disk.json crashed the conversion.
        let quiet = cfg.quietHours.isFinite ? min(max(cfg.quietHours, 1), 24 * 365) : 24
        let cutoff = time(nil) - Int(quiet * 3600)
        let me = geteuid()
        var seen = 0
        for root in cfg.distinctRoots {
            guard access(root, R_OK) == 0 else { unreadable.append(root); continue }
            var argv: [UnsafeMutablePointer<CChar>?] = [strdup(root), nil]
            defer { free(argv[0]) }
            guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { unreadable.append(root); continue }
            defer { fts_close(fts) }
            // A root is either one repo or a folder of repos.
            let rootIsRepo = access(root + "/.git", F_OK) == 0
            var repo = -1
            if rootIsRepo { repos.append(RepoUse(name: (root as NSString).lastPathComponent)); repo = repos.count - 1 }
            let repoLevel: Int16 = rootIsRepo ? 0 : 1
            while let e = fts_read(fts) {
                let info = Int32(e.pointee.fts_info)
                let name = UnsafePointer(e.pointee.fts_path!) + Int(e.pointee.fts_pathlen) - Int(e.pointee.fts_namelen)
                if info == FTS_D {
                    if strcmp(name, ".git") == 0 { fts_set(fts, e, FTS_SKIP); continue }
                    if e.pointee.fts_level == repoLevel, !rootIsRepo {
                        repos.append(RepoUse(name: String(cString: name))); repo = repos.count - 1
                    }
                    // A folder directly inside <repo>/.claude/worktrees is one agent worktree.
                    if e.pointee.fts_level == repoLevel + 3, repo >= 0,
                       (String(cString: e.pointee.fts_path) as NSString).deletingLastPathComponent.hasSuffix("/.claude/worktrees") { repos[repo].worktrees += 1 }
                    continue
                }
                guard info == FTS_F, let sp = e.pointee.fts_statp else { continue }
                let st = sp.pointee
                seen += 1
                let owner = rootIsRepo || e.pointee.fts_level > repoLevel ? repo : -1   // a loose file beside the repos belongs to none
                if owner >= 0 { repos[owner].bytes += UInt64(st.st_blocks) * 512 }
                if strncmp(name, tempPrefix, tempPrefix.utf8.count) == 0 {
                    // A temp file from a run that was cut short. Ours, never a person's: safe to remove once stale.
                    // Judged by change time, which the clone sets when it's made (mtime is copied from the old file).
                    // Not on a dry run, which promises to change nothing. Flags cleared first: a lock copied onto it stranded it.
                    if apply, st.st_ctimespec.tv_sec < time(nil) - 3600 { lchflags(e.pointee.fts_path, 0); unlink(e.pointee.fts_path) }
                    continue
                }
                // Only your own files: a clone can't keep another owner (root, after `sudo npm i`), so it would quietly
                // become yours. And never a locked or append-only file: its flags carried over to the temp copy and
                // made it impossible to remove.
                guard st.st_size >= cfg.minBytes, st.st_nlink == 1, st.st_mtimespec.tv_sec < cutoff, st.st_uid == me,
                      st.st_flags & UInt32(UF_COMPRESSED | UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) == 0 else { continue }
                entries.append(Entry(path: String(cString: e.pointee.fts_path), size: st.st_size, ino: st.st_ino,
                                     dev: st.st_dev, mtime: st.st_mtimespec, ctime: st.st_ctimespec, repo: owner))
            }
        }
        state.repos = repos
        state.unreadable = unreadable
        state.filesSeen = seen
        return entries
    }

    /// Where on the disk a file's first block lives. Two files with the same answer already share storage.
    public static func firstBlock(_ path: String) -> Int64? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // struct log2phys is packed to 20 bytes: flags (4), byte count (8), offset (8).
        var buf = [UInt8](repeating: 0, count: 20)
        return buf.withUnsafeMutableBytes { p -> Int64? in
            p.storeBytes(of: Int64(4096), toByteOffset: 4, as: Int64.self)
            p.storeBytes(of: Int64(0), toByteOffset: 12, as: Int64.self)
            guard fcntl(fd, F_LOG2PHYS_EXT, p.baseAddress!) == 0 else { return nil }
            return p.loadUnaligned(fromByteOffset: 12, as: Int64.self)
        }
    }

    static func hash(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)   // don't push other apps' files out of memory to read ours
        var h = SHA256()
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 { return nil }
            if n == 0 { break }
            buf.withUnsafeBytes { h.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<n])) }
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// True only if both files hold exactly the same bytes.
    static func sameBytes(_ a: String, _ b: String) -> Bool {
        let fa = open(a, O_RDONLY | O_NOFOLLOW), fb = open(b, O_RDONLY | O_NOFOLLOW)
        defer { if fa >= 0 { close(fa) }; if fb >= 0 { close(fb) } }
        guard fa >= 0, fb >= 0 else { return false }
        _ = fcntl(fa, F_NOCACHE, 1); _ = fcntl(fb, F_NOCACHE, 1)
        var ba = [UInt8](repeating: 0, count: 1 << 20), bb = ba
        while true {
            let na = ba.withUnsafeMutableBytes { read(fa, $0.baseAddress, $0.count) }
            guard na >= 0 else { return false }
            var got = 0
            while got < na {
                let nb = bb.withUnsafeMutableBytes { read(fb, $0.baseAddress! + got, na - got) }
                guard nb > 0 else { return false }
                got += nb
            }
            if na == 0 { return bb.withUnsafeMutableBytes { read(fb, $0.baseAddress, 1) } == 0 }
            if memcmp(ba, bb, na) != 0 { return false }
        }
    }

    enum Swap { case shared, changed, differs, failed }
    private static var tempCount = 0

    /// Replaces `dst` with a clone of `src`, keeping dst's own dates, permissions and attributes.
    /// Does nothing unless every byte matches and dst hasn't changed since it was scanned.
    static func replaceWithClone(src: String, dst: Entry, open: OpenFiles = OpenFiles()) -> Swap {
        // A file with an access list: it carried over to the temp copy too, and a "deny delete" entry stranded it.
        if let acl = acl_get_link_np(dst.path, ACL_TYPE_EXTENDED) { acl_free(UnsafeMutableRawPointer(acl)); return .failed }
        tempCount += 1
        let tmp = (dst.path as NSString).deletingLastPathComponent + "/\(tempPrefix)\(getpid())-\(tempCount)"
        guard clonefile(src, tmp, UInt32(CLONE_NOFOLLOW)) == 0 else { return .failed }
        var keepTemp = false
        defer { if !keepTemp { lchflags(tmp, 0); unlink(tmp) } }
        // The clone is a frozen picture of src. Compare that picture, not src itself, with dst.
        guard sameBytes(tmp, dst.path) else { return .differs }
        // Make the clone look like dst: drop what it inherited from src, then copy dst's own metadata.
        let size = listxattr(tmp, nil, 0, XATTR_NOFOLLOW)
        if size > 0 {
            var names = [CChar](repeating: 0, count: size)
            let got = listxattr(tmp, &names, size, XATTR_NOFOLLOW)
            var i = 0
            while i < got { let n = String(cString: Array(names[i...])); removexattr(tmp, n, XATTR_NOFOLLOW); i += n.utf8.count + 1 }
        }
        guard copyfile(dst.path, tmp, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) == 0 else { return .failed }
        // Last look: if anyone touched dst while we worked, leave it exactly as it is. Change time too: a write that
        // puts mtime back (`touch -r`, `rsync -t`), or a chmod after the metadata was copied, leaves mtime alone.
        var now = stat()
        guard lstat(dst.path, &now) == 0, now.st_ino == dst.ino, now.st_size == dst.size, now.st_nlink == 1,
              now.st_mtimespec.tv_sec == dst.mtime.tv_sec, now.st_mtimespec.tv_nsec == dst.mtime.tv_nsec,
              now.st_ctimespec.tv_sec == dst.ctime.tv_sec, now.st_ctimespec.tv_nsec == dst.ctime.tv_nsec else { return .changed }
        // Its creation date too: copying metadata leaves the clone with src's.
        var list = attrlist(bitmapcount: u_short(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: attrgroup_t(ATTR_CMN_CRTIME),
                            volattr: 0, dirattr: 0, fileattr: 0, forkattr: 0)
        var born = now.st_birthtimespec
        guard setattrlist(tmp, &list, &born, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW)) == 0 else { return .failed }
        // Never swap a file some program has open: it would go on writing to the old copy, and those writes would vanish.
        guard !open.contains(dev: dst.dev, ino: dst.ino) else { return .changed }
        // Swap, don't overwrite: the old file stays whole under the temp name until we've looked once more. A program
        // could have opened or written it in the moment before the swap (a cached open-files list let a write vanish).
        // Under its temp name nobody can open it any more, so a fresh look now is final. The swap itself bumps the
        // change time, so judge by size, modified date and open handles.
        guard renamex_np(tmp, dst.path, UInt32(RENAME_SWAP)) == 0 else { return .failed }
        var old = stat()
        let untouched = lstat(tmp, &old) == 0 && old.st_ino == dst.ino && old.st_size == dst.size
            && old.st_mtimespec.tv_sec == dst.mtime.tv_sec && old.st_mtimespec.tv_nsec == dst.mtime.tv_nsec
            && !open.contains(dev: dst.dev, ino: dst.ino, fresh: true)
        if untouched { return .shared }   // the deferred unlink removes the old copy
        // Put the old file, with whatever was written to it, back under its name.
        if renamex_np(tmp, dst.path, UInt32(RENAME_SWAP)) != 0 { keepTemp = true; return .failed }
        return .changed
    }

    /// Files that programs have open, by disk and file number: one look at every process, repeated when over a second
    /// old. Asking the kernel about each file instead took 35 ms a file. The check only sees processes owned by your account.
    final class OpenFiles {
        private struct ID: Hashable { let dev: Int32; let ino: UInt64 }
        private var ids: Set<ID> = []
        private var at = 0.0

        /// `fresh`: look again now. After a swap a list even a second old can miss a file opened just before it.
        func contains(dev: Int32, ino: UInt64, fresh: Bool = false) -> Bool {
            if fresh || FastPath.now() - at > 1 { refresh() }
            return ids.contains(ID(dev: dev, ino: ino))
        }

        private func refresh() {
            var out = Set<ID>()
            let count = proc_listallpids(nil, 0)
            var pids = [Int32](repeating: 0, count: Int(max(0, count)) + 64)
            let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
            let fdSize = MemoryLayout<proc_fdinfo>.stride
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)
            for pid in pids.prefix(Int(max(0, got))) where pid > 0 {
                var bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * fdSize))
                // A full buffer may have cut the list short (a growing 8x once still could: a database with 5000
                // files open). Ask how much room it needs and grow until the answer fits with space to spare.
                while bytes > 0, Int(bytes) >= fds.count * fdSize, fds.count < 1 << 20 {
                    let need = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)) / fdSize
                    fds = [proc_fdinfo](repeating: proc_fdinfo(), count: max(fds.count * 2, need + 64))
                    bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * fdSize))
                }
                guard bytes > 0 else { continue }
                for fd in fds.prefix(Int(bytes) / fdSize) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                    var v = vnode_fdinfo()
                    let size = Int32(MemoryLayout<vnode_fdinfo>.size)
                    guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEINFO, &v, size) == size else { continue }
                    out.insert(ID(dev: Int32(bitPattern: UInt32(truncatingIfNeeded: v.pvi.vi_stat.vst_dev)), ino: v.pvi.vi_stat.vst_ino))
                }
            }
            ids = out
            at = FastPath.now()
        }
    }

    public struct ShareResult {
        public var candidates = 0
        public var newlyShared = 0
        public var couldShare: UInt64 = 0
        public var skipped = 0
        public var freed: UInt64 = 0
        public var state = State()
    }

    /// Finds identical files and stores them once. With `apply` false it only counts.
    public static func share(apply: Bool, progress: ((String) -> Void)? = nil) -> ShareResult? {
        guard let fd = lock() else { return nil }
        defer { close(fd) }
        let started = Date(), before = space().free
        let cfg = config()
        var st = state()
        let entries = scan(cfg, state: &st, apply: apply)
        progress?("Looked at \(st.filesSeen.formatted()) files in \(Int(Date().timeIntervalSince(started)))s. Comparing \(entries.count.formatted()) big enough to matter.")

        // Hashes remembered from earlier runs. A file is the same file if its id, size and change time match.
        var known: [String: String] = [:]
        if let text = try? String(contentsOf: hashesURL, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let p = line.split(separator: "\t"); if p.count == 2 { known[String(p[0])] = String(p[1]) }
            }
        }
        var fresh: [String: String] = [:]
        func digest(_ e: Entry) -> String? {
            // Change time too: content rewritten with its modified date put back (`touch -r`, `rsync -t`) kept an old hash.
            let key = "\(e.dev):\(e.ino):\(e.size):\(e.mtime.tv_sec):\(e.mtime.tv_nsec):\(e.ctime.tv_sec):\(e.ctime.tv_nsec)"
            if let h = known[key] ?? fresh[key] { fresh[key] = h; return h }
            guard let h = hash(e.path) else { return nil }
            fresh[key] = h
            return h
        }

        var res = ShareResult()
        let openFiles = OpenFiles()
        var sharedBytes: UInt64 = 0, sharedFiles = 0
        var repoShared = [UInt64](repeating: 0, count: st.repos.count)
        func count(_ files: [Entry], except keep: Int = 1) {
            for e in files.dropFirst(keep) { sharedBytes += UInt64(e.size); sharedFiles += 1; if e.repo >= 0 { repoShared[e.repo] += UInt64(e.size) } }
        }
        for (_, files) in Dictionary(grouping: entries, by: { SizeKey(dev: $0.dev, size: $0.size) }) where files.count > 1 {
            // Files that already sit on the same disk blocks need no reading at all.
            var classes: [Int64: [Entry]] = [:]
            var lone: Int64 = -1
            for e in files {
                if let b = firstBlock(e.path), b > 0 { classes[b, default: []].append(e) }
                else { classes[lone] = [e]; lone -= 1 }
            }
            if classes.count == 1 { count(files); continue }
            var byHash: [String: [[Entry]]] = [:]
            for group in classes.values { if let h = digest(group[0]) { byHash[h, default: []].append(group) } }
            for var groups in byHash.values {
                groups.sort { $0.count > $1.count }   // the biggest group is the source: fewest files to replace
                count(groups[0])
                let src = groups[0][0]
                for group in groups.dropFirst() {
                    count(group)   // already shared among themselves
                    // The group's blocks are stored once, so moving the whole group frees them once.
                    res.couldShare += UInt64(group[0].size)
                    var moved = 0
                    for dst in group {
                        res.candidates += 1
                        guard apply else { continue }
                        switch replaceWithClone(src: src.path, dst: dst, open: openFiles) {
                        case .shared: res.newlyShared += 1; moved += 1
                        case .changed, .differs, .failed: res.skipped += 1
                        }
                    }
                    // Only when every file of the group has moved are its old blocks gone; one left behind still holds them.
                    if moved == group.count {
                        sharedBytes += UInt64(group[0].size); sharedFiles += 1
                        if group[0].repo >= 0 { repoShared[group[0].repo] += UInt64(group[0].size) }
                    }
                }
            }
        }
        // Dry runs keep what they read too (merged with what's known), so a second dry run doesn't read every file again.
        if !apply { for (k, v) in known where fresh[k] == nil { fresh[k] = v } }
        try? fresh.map { "\($0.key)\t\($0.value)" }.joined(separator: "\n").write(to: hashesURL, atomically: true, encoding: .utf8)
        for i in st.repos.indices { st.repos[i].shared = repoShared[i] }
        st.repos = st.repos.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
        st.sharedBytes = sharedBytes; st.sharedFiles = sharedFiles
        st.seconds = Date().timeIntervalSince(started)
        let after = space().free
        res.freed = after > before ? after - before : 0
        if apply {
            st.lastShare = Date(); st.lastNewlyShared = res.newlyShared; st.lastFreed = res.freed; st.totalFreed += res.freed
            save(st)
            Measure.append("disk.jsonl", ["kind": "share", "seconds": st.seconds, "files": st.filesSeen, "newly_shared": res.newlyShared,
                                          "skipped": res.skipped, "freed_mb": Int(res.freed >> 20), "shared_mb": Int(sharedBytes >> 20), "free_mb": Int(after >> 20)])
            if res.newlyShared > 0 { log("stored \(res.newlyShared) identical files once, freeing about \(formatBytes(res.freed)).") }
        }
        res.state = st
        return res
    }

    // MARK: - New worktrees start shared

    static let lockfiles = ["package-lock.json", "pnpm-lock.yaml", "bun.lock", "bun.lockb", "yarn.lock"]

    /// Every `<repo>/.claude/worktrees` folder under the roots.
    public static func worktreeFolders(_ cfg: Config = config()) -> [String] {
        var out: [String] = []
        for root in cfg.distinctRoots {
            let direct = root + "/.claude/worktrees"
            if isDir(direct) { out.append(direct); continue }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
                let p = "\(root)/\(name)/.claude/worktrees"
                if isDir(p) { out.append(p) }
            }
        }
        return out.sorted()
    }

    static func ignores(_ tree: String, _ name: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", tree, "check-ignore", "-q", name]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// A worktree's own git folder: `.git` is a file there, naming it.
    static func gitDir(_ tree: String) -> String? {
        if isDir(tree + "/.git") { return tree + "/.git" }
        guard let text = FastPath.read(tree + "/.git"), text.hasPrefix("gitdir: ") else { return nil }
        let path = text.dropFirst(8).trimmingCharacters(in: .whitespacesAndNewlines)
        let full = path.hasPrefix("/") ? path : tree + "/" + path
        return isDir(full) ? full : nil
    }

    static func isDir(_ p: String) -> Bool { var st = stat(); return lstat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR }

    /// Every lockfile it has, in a fixed order. All must match: a repo with a stale package-lock.json beside the
    /// pnpm-lock.yaml it really uses matched on the stale one alone.
    static func lockfile(in dir: String) -> [Data?]? {
        let all = lockfiles.map { FileManager.default.contents(atPath: "\(dir)/\($0)") }
        return all.contains { $0 != nil } ? all : nil
    }

    /// Gives worktrees that have no `node_modules` yet a clone of one that matches their lockfile exactly:
    /// the main checkout's, or another worktree's. A clone takes almost no space and a few seconds,
    /// where an install takes a gigabyte and minutes. Returns how many worktrees it helped and whether any were still being created.
    @discardableResult
    public static func adopt() -> (adopted: Int, young: Bool) {
        // One disk job at a time: two adopting the same worktree at once would race on its temp folder and rename.
        guard let fd = lock() else { return (0, false) }
        defer { close(fd) }
        var adopted = 0, young = false
        for folder in worktreeFolders() {
            let repo = ((folder as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
            let trees = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).map { "\(folder)/\($0)" }.filter(isDir)
            for tree in trees where !FileManager.default.fileExists(atPath: tree + "/node_modules") {
                var st = stat()
                if lstat(tree, &st) == 0, time(nil) - st.st_birthtimespec.tv_sec < 60 { young = true }
                guard FileManager.default.fileExists(atPath: tree + "/package.json"), let want = lockfile(in: tree) else { continue }
                let donor = ([repo] + trees.filter { $0 != tree }).first { d in
                    isDir(d + "/node_modules") && lockfile(in: d) == want
                }
                // Never add files git would show as new. Asked as a folder: asked as a file, git said `node_modules/`
                // (GitHub's own Node template) didn't cover it, and adopting never ran for most repos.
                guard let donor, ignores(tree, "node_modules/") else { continue }
                // Clone under a private name first, so a half-made folder is never seen as node_modules. Inside the
                // worktree's git folder, where git never shows it, and clear of anything a cut-short run left there.
                guard let gitDir = gitDir(tree) else { continue }
                let prefix = "\(tempPrefix)modules-"
                for old in (try? FileManager.default.contentsOfDirectory(atPath: gitDir)) ?? [] where old.hasPrefix(prefix) {
                    try? FileManager.default.removeItem(atPath: "\(gitDir)/\(old)")
                }
                let tmp = "\(gitDir)/\(prefix)\(getpid())"
                guard clonefile(donor + "/node_modules", tmp, 0) == 0 else {
                    try? FileManager.default.removeItem(atPath: tmp)   // a clone that failed partway (a full disk) leaves part of itself
                    continue
                }
                if rename(tmp, tree + "/node_modules") == 0 {
                    adopted += 1
                    log("new worktree \((tree as NSString).lastPathComponent) in \((repo as NSString).lastPathComponent) shares node_modules with \(donor == repo ? "the main checkout" : (donor as NSString).lastPathComponent).")
                } else {
                    try? FileManager.default.removeItem(atPath: tmp)   // someone made node_modules first; drop our private clone
                }
            }
        }
        if adopted > 0 {
            var s = state(); s.adopted += adopted; save(s)
            Measure.append("disk.jsonl", ["kind": "adopt", "worktrees": adopted])
        }
        return (adopted, young)
    }

    // MARK: - Trim package caches

    /// Each tool's own way of dropping cache it no longer needs. Everything here can be downloaded again.
    static let gentle = ["pnpm store prune", "uv cache prune", "npm cache verify", "brew cleanup --prune=7"]
    /// Only when the disk is nearly full: empties whole caches.
    static let deep = ["npm cache clean --force", "bun pm cache rm", "python3 -m pip cache purge", "go clean -cache"]

    public static func trim(progress: ((String) -> Void)? = nil) -> UInt64? {
        // One disk job at a time: a `share` running meanwhile saved its own copy of the state over this one's record,
        // and trimming (deep trimming, when the disk is nearly full) ran again the next cycle.
        guard let fd = lock() else { return nil }
        defer { close(fd) }
        let (before, total) = space()
        let nearlyFull = total > 0 && Double(before) / Double(total) < 0.10
        var ran: [String] = []
        for cmd in gentle + (nearlyFull ? deep : []) {
            let tool = String(cmd.split(separator: " ")[0])
            // A login shell, so tools set up in the shell profile (nvm's npm, uv, bun) are found.
            // In its own process group, so a tool that runs past 10 minutes is stopped with everything it started
            // (stopping only the shell left brew or npm running on their own).
            guard let status = runGroup(["/bin/zsh", "-lic", "command -v \(tool) >/dev/null 2>&1 || exit 127; \(cmd)"], limit: 600) else { continue }
            if status != 127 { ran.append(tool); progress?("Ran `\(cmd)`.") }
        }
        let after = space().free
        let freed = after > before ? after - before : 0
        var s = state(); s.lastTrim = Date(); s.trimFreed += freed; save(s)
        Measure.append("disk.jsonl", ["kind": "trim", "tools": ran, "deep": nearlyFull, "freed_mb": Int(freed >> 20)])
        log("trimmed package caches (\(ran.joined(separator: ", "))), freeing about \(formatBytes(freed)).")
        return freed
    }

    /// Runs a command in its own session (so its own process group) with no input or output. A session, not just a
    /// group: run from a terminal, `zsh -lic` in a background group stops itself trying to take the terminal. Its exit status, or nil if it couldn't start
    /// or ran past `limit` seconds (then it and everything it started are stopped).
    static func runGroup(_ argv: [String], limit: Double) -> Int32? {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in [0, 1, 2] { posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0) }
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Nothing but 0, 1 and 2 passed on (opened above), so no lock or log of ours outlives the command.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let cargs = argv.map { strdup($0) } + [nil]
        defer { cargs.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, argv[0], &actions, &attr, cargs, environ) == 0 else { return nil }
        let deadline = Date().addingTimeInterval(limit)
        var status: Int32 = 0
        while waitpid(pid, &status, WNOHANG) == 0 {
            if Date() > deadline {
                kill(-pid, SIGTERM)
                for _ in 0..<50 where waitpid(pid, &status, WNOHANG) == 0 { usleep(100_000) }
                kill(-pid, SIGKILL)
                waitpid(pid, &status, 0)
                return nil
            }
            usleep(200_000)
        }
        return status & 0x7F == 0 ? (status >> 8) & 0xFF : 128 + (status & 0x7F)
    }

    // MARK: - Scheduled maintenance

    /// What launchd runs: every six hours, and the moment a worktree folder changes.
    /// Each part does nothing when it has nothing to do.
    public static func keep() {
        // A broken disk.json would fall back to the default folders, ones you may never have chosen.
        guard configReadable else { print("\(Date()) disk.json can't be read as settings; doing nothing until it's fixed."); return }
        // A worktree that's seconds old may still be checking out; look again until it settles.
        var tries = 0
        while adopt().young, tries < 12 { sleep(5); tries += 1 }
        let s = state()
        if s.lastShare.map({ Date().timeIntervalSince($0) >= 6 * 3600 - 600 }) ?? true { _ = share(apply: true) }
        if s.lastTrim.map({ Date().timeIntervalSince($0) > 7 * 86400 }) ?? true { _ = trim() }
    }

    // MARK: - Run at login and every six hours

    static let label = "dev.headroom.disk"
    static var plist: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist") }
    public static var isInstalled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    public static func install(executable: String) throws {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Headroom-disk.log").path
        let spec: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, "disk", "keep"],
            "RunAtLoad": true,
            "StartInterval": 6 * 3600,
            "WatchPaths": worktreeFolders(),     // a new worktree wakes it at once
            "ProcessType": "Background",         // lowest priority for chip and disk
            "LowPriorityIO": true,
            "Nice": 10,
            "StandardOutPath": logs, "StandardErrorPath": logs,
        ]
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: spec, format: .xml, options: 0).write(to: plist)
        launchctl("bootout", "gui/\(getuid())/\(label)")
        // Right after a bootout launchd often refuses for a moment; it used to fail quietly and say disk care was on.
        for attempt in 0..<25 {
            if launchctl("bootstrap", "gui/\(getuid())", plist.path) == 0 { return }
            if attempt < 24 { usleep(200_000) }
        }
        throw NSError(domain: "Headroom", code: 2, userInfo: [NSLocalizedDescriptionKey: "launchd would not start the disk job. Try again in a moment."])
    }

    public static func uninstall() {
        launchctl("bootout", "gui/\(getuid())/\(label)")
        try? FileManager.default.removeItem(at: plist)
    }

    @discardableResult
    private static func launchctl(_ args: String...) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus
    }

    // MARK: - Words for people and agents

    private enum Warning: UInt8 { case clear, low, veryLow, critical }

    /// All hooks share one warning per low-space episode. Warn again at half
    /// and a quarter of the limit. A 1 GB buffer stops repeats at the boundary.
    public static func hookNote() -> String? {
        let (free, total) = space()
        guard total > 0 else { return nil }
        let limit = max(10 << 30, total / 20)
        let warned = FastPath.stateDir + "/disk-warned"
        let level: Warning
        switch free {
        case ..<(limit / 4): level = .critical
        case ..<(limit / 2): level = .veryLow
        case ..<limit: level = .low
        default:
            var info = stat()
            guard free >= limit + (1 << 30), stat(warned, &info) == 0, info.st_size > 0 else { return nil }
            level = .clear
        }
        // Checking and then touching the file let concurrent hooks all speak.
        if access(FastPath.stateDir, F_OK) != 0 { _ = Governor.stateDir }
        let fd = open(warned, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd >= 0 {
            defer { close(fd) }
            guard Runner.lock(fd, within: 0.05) else { return nil }
            var byte: UInt8 = 0
            let previous = pread(fd, &byte, 1, 0) == 1 ? Warning(rawValue: byte) ?? .clear : .clear
            if level == .clear {
                if previous != .clear { _ = ftruncate(fd, 0) }
                return nil
            }
            guard level.rawValue > previous.rawValue else { return nil }
            byte = level.rawValue
            _ = pwrite(fd, &byte, 1, 0)
        }
        guard level != .clear else { return nil }
        return "Disk is nearly full on this Mac. \(formatBytes(free)) free of \(formatBytes(total)). Avoid new installs, builds and big copies. Run `headroom disk share` to store identical files once."
    }

    public static func summaryLine() -> String {
        let (free, total) = space(), s = state()
        let saved = s.sharedBytes > 0 ? "  ·  sharing saves about \(formatBytes(s.sharedBytes))" : ""
        return "Disk: \(formatBytes(free)) free of \(formatBytes(total))\(saved)"
    }

    public static func statusText() -> String {
        let (free, total) = space(), s = state(), cfg = config()
        func ago(_ d: Date?) -> String {
            guard let d else { return "never" }
            let m = Int(Date().timeIntervalSince(d) / 60)
            return m < 1 ? "just now" : m < 120 ? "\(m) min ago" : m < 2880 ? "\(m / 60) h ago" : "\(m / 1440) days ago"
        }
        var out = ["\(formatBytes(free)) free of \(formatBytes(total))  ·  \(total > 0 ? Int(Double(total - min(free, total)) / Double(total) * 100) : 0)% full", ""]
        if s.lastShare == nil {
            out.append("Nothing shared yet. Run `headroom disk share`.")
        } else {
            out.append("Sharing saves about \(formatBytes(s.sharedBytes)): \(s.sharedFiles.formatted()) identical files stored once.")
            out.append("Last run \(ago(s.lastShare)), took \(Int(s.seconds))s: \(s.lastNewlyShared.formatted()) newly shared, about \(formatBytes(s.lastFreed)) freed. \(formatBytes(s.totalFreed)) freed in all.")
        }
        if s.adopted > 0 { out.append("\(s.adopted) new worktrees started with shared node_modules.") }
        out.append("Package caches trimmed \(ago(s.lastTrim))\(s.trimFreed > 0 ? ", \(formatBytes(s.trimFreed)) freed in all" : "").")
        if !s.repos.isEmpty {
            out.append("")
            out.append("   On disk    Shared  Worktrees  Repo")
            for r in s.repos.prefix(10) {
                func pad(_ t: String, _ n: Int) -> String { String(repeating: " ", count: max(0, n - t.count)) + t }
                out.append(pad(formatBytes(r.bytes), 10) + pad(formatBytes(r.shared), 10) + pad("\(r.worktrees)", 11) + "  " + r.name)
            }
            out.append("\"On disk\" counts every file as if stored separately; \"Shared\" is how much of that is stored only once.")
        }
        for r in s.unreadable { out.append("Couldn't read \(r). Allow Headroom under System Settings > Privacy & Security > Files and Folders.") }
        out.append("")
        out.append(isInstalled ? "Running every six hours, and whenever a new worktree appears. Watching: \(cfg.roots.joined(separator: ", "))"
                               : "Not running on its own yet. Run `headroom disk install`.")
        let trees = s.repos.reduce(0) { $0 + $1.worktrees }
        if trees > 0 { out.append("\(trees) agent worktrees. Headroom never deletes them: remove finished ones in the Claude app under Settings > System > Storage.") }
        return out.joined(separator: "\n")
    }
}
