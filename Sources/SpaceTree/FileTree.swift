import Foundation
import Darwin
import os

indirect enum SharedAllocation {
    case data(id: UInt64, bytes: Int64, total: Int64)
}

// Published only after construction; unchanged subtrees are shared across snapshots.
final class FileNode: @unchecked Sendable {
    let name: String
    let isDirectory: Bool
    let isLink: Bool
    let isVolumeBoundary: Bool
    let isPendingScan: Bool
    private let hasSharedAllocations: Bool
    let ownError: Int32
    let children: [FileNode]
    let logicalBytes: Int64
    let allocatedBytes: Int64
    let fileCount: Int
    let folderCount: Int
    let unreadableCount: Int
    let excludedVolumeCount: Int
    let pendingFolderCount: Int
    private let sharedAllocation: SharedAllocation?

    init(name: String, isDirectory: Bool = false, isLink: Bool = false,
         logical: Int64 = 0, allocated: Int64 = 0, children: [FileNode] = [], error: Int32 = 0,
         isVolumeBoundary: Bool = false, isPendingScan: Bool = false, sharedAllocation: SharedAllocation? = nil) {
        self.name = name
        self.isDirectory = isDirectory
        self.isLink = isLink
        self.isVolumeBoundary = isVolumeBoundary
        self.isPendingScan = isPendingScan
        self.ownError = error
        self.sharedAllocation = sharedAllocation
        hasSharedAllocations = sharedAllocation != nil || children.contains(where: \.hasSharedAllocations)
        self.children = children.sorted {
            $0.allocatedBytes == $1.allocatedBytes ? $0.name < $1.name : $0.allocatedBytes > $1.allocatedBytes
        }
        logicalBytes = children.reduce(max(0, logical)) { $0 + $1.logicalBytes }
        allocatedBytes = children.reduce(max(0, allocated)) { $0 + $1.allocatedBytes }
        fileCount = children.reduce(isDirectory ? 0 : 1) { $0 + $1.fileCount }
        folderCount = children.reduce(isDirectory ? 1 : 0) { $0 + $1.folderCount }
        unreadableCount = children.reduce(error == 0 ? 0 : 1) { $0 + $1.unreadableCount }
        excludedVolumeCount = children.reduce(isVolumeBoundary ? 1 : 0) { $0 + $1.excludedVolumeCount }
        pendingFolderCount = children.reduce(isPendingScan ? 1 : 0) { $0 + $1.pendingFolderCount }
    }

    func node(at components: ArraySlice<String>) -> FileNode? {
        var node = self
        for name in components {
            guard let child = node.children.first(where: { $0.name == name }) else { return nil }
            node = child
        }
        return node
    }

    func replacing(_ components: ArraySlice<String>, with replacement: FileNode) -> FileNode {
        guard let first = components.first else { return replacement }
        let rest = components.dropFirst()
        return FileNode(name: name, isDirectory: isDirectory, children: children.map {
            $0.name == first ? $0.replacing(rest, with: replacement) : $0
        }, error: ownError, isVolumeBoundary: isVolumeBoundary, isPendingScan: isPendingScan)
    }

    func accountingForSharedAllocations() -> FileNode {
        var seen = Set<UInt64>()
        func account(_ node: FileNode) -> FileNode {
            guard node.hasSharedAllocations else { return node }
            if case let .data(id, dataBytes, totalBytes)? = node.sharedAllocation {
                let bytes = seen.insert(id).inserted ? totalBytes : totalBytes - dataBytes
                guard bytes != node.allocatedBytes else { return node }
                return FileNode(name: node.name, logical: node.logicalBytes, allocated: bytes, sharedAllocation: node.sharedAllocation)
            }
            var changes: [String: FileNode] = [:]
            // Name order keeps the owner stable across parallel publications and incremental rescans.
            for child in node.children.filter(\.hasSharedAllocations).sorted(by: { $0.name < $1.name }) {
                let updated = account(child)
                if updated !== child { changes[child.name] = updated }
            }
            guard !changes.isEmpty else { return node }
            return FileNode(name: node.name, isDirectory: true, children: node.children.map { changes[$0.name] ?? $0 },
                            error: node.ownError, isVolumeBoundary: node.isVolumeBoundary, isPendingScan: node.isPendingScan)
        }
        return account(self)
    }
}

final class ScanToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

enum ScanError: LocalizedError {
    case cancelled
    case filesystem(String, Int32)
    var errorDescription: String? {
        switch self {
        case .cancelled: return "스캔이 취소되었습니다."
        case let .filesystem(path, code): return "\(path): \(String(cString: strerror(code)))"
        }
    }
}

struct ScanResult {
    let root: FileNode
    let visited: Int
    let seconds: Double
}

enum FileScanner {
    private static let log = OSLog(subsystem: "local.spacetree", category: "Scanner")
    static func canonicalURL(_ url: URL) -> URL {
        // Foundation can shorten /private/var to /var; FSEvents always reports the real pathname.
        guard let path = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    static func directoryDevice(_ path: String) throws -> dev_t {
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else { throw ScanError.filesystem(path, errno) }
        guard metadata.st_mode & S_IFMT == S_IFDIR else { throw ScanError.filesystem(path, ENOTDIR) }
        return metadata.st_dev
    }

    private static func sharedAllocation(_ path: UnsafePointer<CChar>, allocated: Int64) -> SharedAllocation? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.fileattr = UInt32(ATTR_FILE_DATAALLOCSIZE)
        attributes.forkattr = UInt32(ATTR_CMNEXT_CLONEID)
        var buffer = (UInt64(0), UInt64(0), UInt64(0))
        return withUnsafeMutableBytes(of: &buffer) { bytes in
            guard getattrlist(path, &attributes, bytes.baseAddress, bytes.count,
                              UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED)) == 0,
                  bytes.load(as: UInt32.self) == 20 else { return nil }
            // Attribute data starts with a 4-byte length and uses 4-byte alignment.
            let dataBytes = bytes.loadUnaligned(fromByteOffset: 4, as: Int64.self)
            let id = bytes.loadUnaligned(fromByteOffset: 12, as: UInt64.self)
            guard id != 0, dataBytes > 0 else { return nil }
            return .data(id: id, bytes: min(dataBytes, allocated), total: allocated)
        }
    }

    private struct Frame {
        let name: String
        let level: Int
        let isVolumeBoundary: Bool
        let isPendingScan: Bool
        var children: [FileNode] = []
    }

    // A bounded pool owns independent fts streams; only completed immutable nodes cross workers.
    private final class ScanBatch: @unchecked Sendable {
        private var jobs: [(URL, String)]
        private let root: FileNode
        private let url: URL
        private let workers: Int
        private let partialInterval: UInt64
        private let condition = NSCondition()
        private let publication = NSLock()
        private var next = 0
        private var remaining: Int
        private var aborted = false
        // Workers exchange pending updates under condition; publication alone owns the merged cache.
        private var pendingNodes: [String: FileNode] = [:]
        private var pendingBranches = Set<String>()
        private var nodes: [String: FileNode] = [:]
        private var branches = Set<String>()
        private var visited: Int
        private var active: [String: Int] = [:]
        private var lastProgress = DispatchTime.now().uptimeNanoseconds
        private var lastPartial: UInt64 = 0
        init(root: FileNode, url: URL, jobs: [(URL, String)], visited: Int, workers: Int, partialInterval: UInt64) {
            self.root = root
            self.url = url
            self.workers = workers
            self.partialInterval = partialInterval
            self.jobs = jobs
            remaining = jobs.count
            self.visited = visited
        }
        var needsWork: Bool {
            condition.lock(); defer { condition.unlock() }
            return !aborted && remaining < workers
        }
        func take() -> (URL, String)? {
            condition.lock(); defer { condition.unlock() }
            while next == jobs.count && remaining > 0 && !aborted { condition.wait() }
            guard !aborted, next < jobs.count else { return nil }
            let job = jobs[next]
            next += 1
            // Keep only the waiting frontier, rather than every URL visited during a volume scan.
            if next >= 1024 { jobs.removeFirst(next); next = 0 }
            return job
        }
        func enqueue(_ child: URL, name: String) {
            condition.lock(); defer { condition.unlock() }
            guard !aborted else { return }
            jobs.append((child, name))
            remaining += 1
            var path = url.path
            for component in ChangeBatch.relativeComponents(child.path, root: path).dropLast() {
                path = path == "/" ? path + component : path + "/" + component
                pendingBranches.insert(path)
            }
            condition.broadcast()
        }
        func abort() {
            condition.lock(); aborted = true; condition.broadcast(); condition.unlock()
        }
        func finish(path: String, node: FileNode, count: Int,
                    partial: ((FileNode) -> Void)?, progress: ((Int) -> Void)?) {
            condition.lock()
            pendingNodes[path] = node
            active.removeValue(forKey: path)
            visited += max(0, count - 1) // The shallow pass already counted this directory.
            remaining -= 1
            condition.broadcast()
            let now = DispatchTime.now().uptimeNanoseconds
            let report = now - lastProgress > 150_000_000 ? visited + active.values.reduce(0, +) : nil
            if report != nil { lastProgress = now }
            let complete = remaining == 0
            condition.unlock()
            publish(partial, force: complete)
            if let report { progress?(report) }
        }
        func update(path: String, count: Int, node: FileNode? = nil,
                    partial: ((FileNode) -> Void)? = nil, progress: ((Int) -> Void)? = nil) {
            condition.lock()
            active[path] = max(0, count - 1)
            if let node { pendingNodes[path] = node }
            let now = DispatchTime.now().uptimeNanoseconds
            let report = now - lastProgress > 150_000_000 ? visited + active.values.reduce(0, +) : nil
            if report != nil { lastProgress = now }
            condition.unlock()
            if node != nil { publish(partial) }
            if let report { progress?(report) }
        }
        private func publish(_ callback: ((FileNode) -> Void)?, force: Bool = false) {
            // Coalesce overlapping publications so other workers keep scanning instead of waiting.
            guard let callback, publication.try() else { return }
            defer { publication.unlock() }
            condition.lock()
            let now = DispatchTime.now().uptimeNanoseconds
            guard !aborted, force || now - lastPartial >= partialInterval else {
                condition.unlock()
                return
            }
            lastPartial = now
            condition.unlock()
            callback(mergedRoot())
        }
        func result() -> (FileNode, Int) {
            publication.lock(); defer { publication.unlock() }
            condition.lock()
            let visited = self.visited
            condition.unlock()
            return (mergedRoot(), visited)
        }
        private func mergedRoot() -> FileNode {
            condition.lock()
            let updates = pendingNodes
            let newBranches = pendingBranches
            pendingNodes = [:]
            pendingBranches = []
            condition.unlock()
            nodes.merge(updates) { _, latest in latest }
            branches.formUnion(newBranches)
            func merge(_ node: FileNode, at path: String, isRoot: Bool = false) -> FileNode {
                guard isRoot || branches.contains(path) else { return node }
                let children = node.children.map { child -> FileNode in
                    guard child.isDirectory else { return child }
                    let childPath = path == "/" ? path + child.name : path + "/" + child.name
                    return merge(nodes[childPath] ?? child, at: childPath)
                }
                return FileNode(name: node.name, isDirectory: node.isDirectory, children: children,
                                error: node.ownError, isVolumeBoundary: node.isVolumeBoundary, isPendingScan: node.isPendingScan)
            }
            return merge(root, at: url.path, isRoot: true)
        }
    }

    static func scan(_ url: URL, token: ScanToken = ScanToken(),
                     parallelism: Int = 4,
                     onDevice expectedDevice: dev_t? = nil,
                     partialInterval: TimeInterval = 0.5,
                     partial: ((FileNode) -> Void)? = nil,
                     progress: ((Int) -> Void)? = nil) throws -> ScanResult {
        let signpost = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: "Scan", signpostID: signpost)
        defer { os_signpost(.end, log: log, name: "Scan", signpostID: signpost) }
        let start = DispatchTime.now().uptimeNanoseconds
        let interval = UInt64(max(0, partialInterval) * 1e9)
        let device = try directoryDevice(url.path)
        if let expectedDevice, device != expectedDevice { throw ScanError.filesystem(url.path, EXDEV) }
        var volume = statfs()
        let trackClones = statfs(url.path, &volume) == 0 && withUnsafeBytes(of: &volume.f_fstypename) {
            $0.starts(with: "apfs\0".utf8)
        }
        let publish: ((FileNode) -> Void)? = partial.map { callback in
            { node in callback(node.accountingForSharedAllocations()) }
        }
        let (shallow, jobs) = try walk(url, device: device, trackClones: trackClones, token: token, splitChildren: parallelism > 1,
                                      partialInterval: interval,
                                      partial: publish.map { callback in { node, _ in callback(node) } }, progress: progress)
        if jobs.isEmpty {
            let root = shallow.root.accountingForSharedAllocations()
            partial?(root)
            return ScanResult(root: root, visited: shallow.visited, seconds: shallow.seconds)
        }
        publish?(shallow.root)
        let workers = min(4, max(1, parallelism))
        let batch = ScanBatch(root: shallow.root, url: url, jobs: jobs, visited: shallow.visited,
                              workers: workers, partialInterval: interval)
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while let (childURL, name) = batch.take() {
                if token.isCancelled { batch.abort(); break }
                do {
                    // A queued parent may have been replaced by a link after the shallow pass.
                    var ancestor = url.path
                    for component in ChangeBatch.relativeComponents(childURL.path, root: url.path) {
                        ancestor = ancestor == "/" ? ancestor + component : ancestor + "/" + component
                        guard try directoryDevice(ancestor) == device else { throw ScanError.filesystem(ancestor, EXDEV) }
                    }
                    let (scan, _) = try walk(childURL, device: device, trackClones: trackClones, token: token, splitChildren: false,
                        shouldHandOff: { batch.needsWork }, handOff: batch.enqueue, partialInterval: interval,
                        partial: publish.map { callback in { node, count in
                            batch.update(path: childURL.path, count: count, node: node, partial: callback)
                        } }) { count in
                        batch.update(path: childURL.path, count: count, progress: progress)
                    }
                    batch.finish(path: childURL.path, node: scan.root, count: scan.visited,
                                 partial: publish, progress: progress)
                } catch ScanError.cancelled { batch.abort(); break }
                catch {
                    let code: Int32
                    if case let ScanError.filesystem(_, value) = error { code = value } else { code = EIO }
                    let node = FileNode(name: name, isDirectory: true, error: code == EXDEV ? 0 : code,
                                        isVolumeBoundary: code == EXDEV)
                    batch.finish(path: childURL.path, node: node,
                                 count: 1, partial: publish, progress: progress)
                }
            }
        }
        if token.isCancelled { throw ScanError.cancelled }
        let (rawRoot, visited) = batch.result()
        let root = rawRoot.accountingForSharedAllocations()
        partial?(root)
        return ScanResult(root: root, visited: visited,
                          seconds: Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
    }

    private static func walk(_ url: URL, device: dev_t, trackClones: Bool, token: ScanToken, splitChildren: Bool,
                             shouldHandOff: (() -> Bool)? = nil, handOff: ((URL, String) -> Void)? = nil,
                             partialInterval: UInt64,
                             partial: ((FileNode, Int) -> Void)? = nil,
                             progress: ((Int) -> Void)? = nil) throws -> (ScanResult, [(URL, String)]) {
        let start = DispatchTime.now().uptimeNanoseconds
        guard let path = strdup(url.path) else { throw ScanError.filesystem(url.path, ENOMEM) }
        defer { free(path) }
        var paths: [UnsafeMutablePointer<CChar>?] = [path, nil]
        guard let stream = paths.withUnsafeMutableBufferPointer({
            fts_open($0.baseAddress, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil)
        }) else { throw ScanError.filesystem(url.path, errno) }
        defer { fts_close(stream) }

        var frames: [Frame] = []
        var root: FileNode?
        var jobs: [(URL, String)] = []
        var visited = 0
        var lastProgress = start
        var lastPartial = start
        while true {
            // errno must be reset just before fts_read, not before other Swift/runtime work.
            errno = 0
            guard let entry = fts_read(stream) else {
                if errno != 0 { throw ScanError.filesystem(url.path, errno) }
                break
            }
            if visited & 127 == 0, token.isCancelled { throw ScanError.cancelled }
            let info = Int32(entry.pointee.fts_info)
            let level = Int(entry.pointee.fts_level)
            let name = withUnsafePointer(to: &entry.pointee.fts_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            var finished: FileNode?
            switch info {
            case FTS_D:
                let boundary = entry.pointee.fts_statp?.pointee.st_dev != device
                if boundary, level == 0 { throw ScanError.filesystem(url.path, EXDEV) }
                let pending = !boundary && level > 0 && (splitChildren && level == 1 || shouldHandOff?() == true)
                frames.append(Frame(name: name, level: level, isVolumeBoundary: boundary,
                                    isPendingScan: pending))
                if boundary || pending { fts_set(stream, entry, FTS_SKIP) }
                visited += 1
            case FTS_DP:
                guard let frame = frames.popLast() else { continue }
                finished = FileNode(name: frame.name, isDirectory: true, children: frame.children,
                                    isVolumeBoundary: frame.isVolumeBoundary,
                                    isPendingScan: frame.isPendingScan)
                if frame.isPendingScan {
                    let child = URL(fileURLWithPath: String(cString: entry.pointee.fts_path))
                    if let handOff { handOff(child, frame.name) }
                    else { jobs.append((child, frame.name)) }
                }
            case FTS_DNR, FTS_ERR, FTS_NS, FTS_DC:
                let frame = frames.last?.level == level ? frames.removeLast() : nil
                if level == 0 { throw ScanError.filesystem(url.path, entry.pointee.fts_errno == 0 ? EACCES : entry.pointee.fts_errno) }
                finished = FileNode(name: name, isDirectory: info == FTS_DNR || frame != nil,
                                    children: frame?.children ?? [], error: entry.pointee.fts_errno == 0 ? EIO : entry.pointee.fts_errno)
                visited += frame == nil ? 1 : 0
            case FTS_SL, FTS_SLNONE:
                if level == 0 { throw ScanError.filesystem(url.path, ENOTDIR) }
                finished = FileNode(name: name, isLink: true)
                visited += 1
            default:
                if level == 0 { throw ScanError.filesystem(url.path, ENOTDIR) }
                let metadata = entry.pointee.fts_statp?.pointee
                let allocated = Int64(metadata?.st_blocks ?? 0) * 512
                // shortcut: skip clone lookups below 256 KiB, revisit with bulk metadata if small clones dominate scans.
                let shared = trackClones && info == FTS_F && allocated >= 256 * 1024
                    ? sharedAllocation(entry.pointee.fts_path, allocated: allocated) : nil
                finished = FileNode(name: name, logical: Int64(metadata?.st_size ?? 0),
                                    allocated: allocated, sharedAllocation: shared)
                visited += 1
            }
            if let node = finished {
                if frames.isEmpty { root = node } else { frames[frames.count - 1].children.append(node) }
            }
            if visited & 4095 == 0 {
                let now = DispatchTime.now().uptimeNanoseconds
                if let partial, now - lastPartial >= partialInterval, !frames.isEmpty {
                    // Share completed subtrees; copy only the open ancestor chain twice per second.
                    var snapshot: FileNode?
                    for frame in frames.reversed() {
                        var children = frame.children
                        if let snapshot { children.append(snapshot) }
                        snapshot = FileNode(name: frame.name, isDirectory: true, children: children,
                                            isVolumeBoundary: frame.isVolumeBoundary, isPendingScan: true)
                    }
                    if let snapshot { partial(snapshot, visited) }
                    lastPartial = now
                }
                if now - lastProgress > 150_000_000 { progress?(visited); lastProgress = now }
            }
        }
        if token.isCancelled { throw ScanError.cancelled }
        guard let root else { throw ScanError.filesystem(url.path, EIO) }
        return (ScanResult(root: root, visited: visited,
                          seconds: Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9), jobs)
    }

    static func refresh(_ root: FileNode, at url: URL, paths: Set<String>, token: ScanToken) throws -> ScanResult {
        let start = DispatchTime.now().uptimeNanoseconds
        let device = try directoryDevice(url.path)
        let roots = ChangeBatch.minimalDirectories(paths, root: url.path, snapshot: root, device: device)
        var updated = root
        var visited = 0
        for path in roots {
            if token.isCancelled { throw ScanError.cancelled }
            let components = ChangeBatch.relativeComponents(path, root: url.path)
            let subtree: ScanResult
            do { subtree = try scan(URL(fileURLWithPath: path), token: token, onDevice: device) }
            catch let error as ScanError {
                // A known protected folder must not block unrelated changes in a whole-volume batch.
                if case let .filesystem(_, code) = error, code == EACCES || code == EPERM,
                   let previous = root.node(at: components[...]),
                   previous.ownError == EACCES || previous.ownError == EPERM { continue }
                throw error
            }
            updated = updated.replacing(components[...], with: subtree.root)
            visited += subtree.visited
        }
        return ScanResult(root: updated.accountingForSharedAllocations(), visited: visited,
                          seconds: Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
    }
}

enum ChangeBatch {
    static func isInside(_ path: String, root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    static func relativeComponents(_ path: String, root: String) -> [String] {
        guard path != root else { return [] }
        return String(path.dropFirst(root == "/" ? 1 : root.count + 1)).split(separator: "/").map(String.init)
    }

    static func minimalDirectories(_ paths: Set<String>, root: String, snapshot: FileNode, device: dev_t) -> [String] {
        var candidates = Set<String>()
        for original in paths where isInside(original, root: root) {
            var path = root
            var directory = root
            var node = snapshot
            // Check every ancestor: lstat(deep) alone follows a replaced parent's symlink.
            for component in relativeComponents(original, root: root) {
                path = path == "/" ? path + component : path + "/" + component
                guard let child = node.children.first(where: { $0.name == component }), child.isDirectory, !child.isVolumeBoundary,
                      (try? FileScanner.directoryDevice(path)) == device else { break }
                node = child
                directory = path
            }
            candidates.insert(directory)
        }
        var accepted: [String] = []
        for path in candidates.sorted() {
            if !accepted.contains(where: { isInside(path, root: $0) }) { accepted.append(path) }
        }
        return accepted
    }
}
