// Combines background FSEvents (working tree) with instant kqueue watchers (Git index/refs).
import Foundation
import CoreServices
import Darwin

final class RepositoryWatcher: @unchecked Sendable {
    private static let eventQueue = DispatchQueue(label: "com.debrief.watcher.events", qos: .utility)
    private static let lifecycleQueue = DispatchQueue(label: "com.debrief.watcher.lifecycle", qos: .utility)

    private struct SendableStream: @unchecked Sendable {
        let ref: FSEventStreamRef
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var stopped = false
        var stream: FSEventStreamRef?
        var sources: [DispatchSourceFileSystemObject] = []
        let watchedRoots: [String]
        let gitDirectories: [String]
        let onChange: @Sendable (Bool) -> Void
        let excludedWorktreeComponents: Set<String> = [
            "node_modules", "runtime", "Build", "build", "dist", "vendor", "target",
            ".gradle", ".idea", ".next", ".cache", "DerivedData", "Pods", ".DS_Store"
        ]
        let ignoredGitPrefixes: [String] = ["objects/", "logs/", "hooks/", "info/", "rr-cache/"]
        let ignoredGitFiles: Set<String> = ["COMMIT_EDITMSG", "MERGE_MSG", "SQUASH_MSG", "FETCH_HEAD"]

        init(watchedRoots: [String], gitDirectories: [String], onChange: @escaping @Sendable (Bool) -> Void) {
            self.watchedRoots = watchedRoots
            self.gitDirectories = gitDirectories
            self.onChange = onChange
        }

        func shouldTrigger(for absolutePath: String) -> (trigger: Bool, immediate: Bool) {
            // Check Git metadata directories first so .git/index and refs are never filtered out.
            for gitDir in gitDirectories {
                if absolutePath == gitDir { return (true, true) }
                let prefix = gitDir.hasSuffix("/") ? gitDir : gitDir + "/"
                if absolutePath.hasPrefix(prefix) {
                    let relative = String(absolutePath.dropFirst(prefix.count))
                    if relative == "index.lock" || relative.hasSuffix(".lock") { return (false, false) }
                    if ignoredGitFiles.contains(relative) { return (false, false) }
                    if ignoredGitPrefixes.contains(where: { relative.hasPrefix($0) }) { return (false, false) }
                    return (true, true)
                }
            }
            // For working tree paths, only inspect components relative to the watched repository root.
            for root in watchedRoots {
                let prefix = root.hasSuffix("/") ? root : root + "/"
                if absolutePath.hasPrefix(prefix) {
                    let relative = absolutePath.dropFirst(prefix.count)
                    for part in relative.split(separator: "/") {
                        if part == ".git" {
                            let afterGit = relative.dropFirst(4)
                            if afterGit.hasPrefix("/") {
                                let gitRel = String(afterGit.dropFirst())
                                if gitRel == "index.lock" || gitRel.hasSuffix(".lock") { return (false, false) }
                                if ignoredGitFiles.contains(gitRel) { return (false, false) }
                                if ignoredGitPrefixes.contains(where: { gitRel.hasPrefix($0) }) { return (false, false) }
                            }
                            return (true, true)
                        }
                        if excludedWorktreeComponents.contains(String(part)) { return (false, false) }
                    }
                    return (true, false)
                }
            }
            return (true, false)
        }
    }

    private let state: State

    init(repositories: [Repository], onChange: @escaping @Sendable (Bool) -> Void) {
        let repoRoots = Array(Set(repositories.map(\.directory).filter { !$0.isEmpty })).sorted()
        var gitDirs = Set<String>()
        var kqueueDirs = Set<String>()
        for repo in repositories {
            if !repo.gitDirectory.isEmpty {
                gitDirs.insert(repo.gitDirectory)
                kqueueDirs.insert(repo.gitDirectory)
            }
            let common = repo.gitCommonDirectory.isEmpty ? repo.gitDirectory : repo.gitCommonDirectory
            if !common.isEmpty {
                gitDirs.insert(common)
                kqueueDirs.insert(common)
                kqueueDirs.insert(common + "/refs/heads")
                kqueueDirs.insert(common + "/refs/remotes")
                if !repo.branch.isEmpty && !repo.isDetached && repo.branch.contains("/") {
                    let parent = (repo.branch as NSString).deletingLastPathComponent
                    if !parent.isEmpty { kqueueDirs.insert(common + "/refs/heads/" + parent) }
                }
            }
        }
        // Only pass paths to FSEvents that aren't already descendants of another watched root.
        var fsEventPaths: [String] = repoRoots
        for gitDir in gitDirs.sorted() {
            let covered = repoRoots.contains { root in
                gitDir == root || gitDir.hasPrefix(root.hasSuffix("/") ? root : root + "/")
            }
            if !covered { fsEventPaths.append(gitDir) }
        }
        let sortedGitDirs = Array(gitDirs).sorted { $0.count > $1.count }
        let state = State(watchedRoots: repoRoots, gitDirectories: sortedGitDirs, onChange: onChange)
        self.state = state
        guard !fsEventPaths.isEmpty || !kqueueDirs.isEmpty else { return }

        // Start kqueue watchers synchronously (<0.1ms) for instant .git/index and ref detection.
        var sources: [DispatchSourceFileSystemObject] = []
        let kqueueTarget = Array(kqueueDirs).sorted()
        for dir in kqueueTarget {
            let fd = open(dir, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .extend, .delete, .attrib],
                queue: Self.eventQueue
            )
            source.setEventHandler { [weak state] in
                guard let state else { return }
                state.lock.lock()
                let stopped = state.stopped
                state.lock.unlock()
                if !stopped { state.onChange(true) }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
        state.lock.lock()
        state.sources = sources
        state.lock.unlock()

        // Start FSEvents on a background serial queue so FSEventStreamStart never stalls @MainActor.
        let watchPaths = fsEventPaths
        guard !watchPaths.isEmpty else { return }
        Self.lifecycleQueue.async {
            state.lock.lock()
            if state.stopped { state.lock.unlock(); return }
            state.lock.unlock()

            let retained = Unmanaged.passRetained(state)
            var context = FSEventStreamContext(
                version: 0,
                info: retained.toOpaque(),
                retain: nil,
                release: { info in
                    guard let info else { return }
                    Unmanaged<State>.fromOpaque(info).release()
                },
                copyDescription: nil
            )
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
            )
            guard let stream = FSEventStreamCreate(nil, { _, info, count, rawPaths, _, _ in
                guard let info else { return }
                let state = Unmanaged<State>.fromOpaque(info).takeUnretainedValue()
                state.lock.lock()
                let stopped = state.stopped
                state.lock.unlock()
                guard !stopped else { return }
                let paths = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
                var shouldFire = false
                var immediate = false
                for index in 0..<count {
                    let decision = state.shouldTrigger(for: String(cString: paths[index]))
                    if decision.trigger {
                        shouldFire = true
                        if decision.immediate { immediate = true; break }
                    }
                }
                if shouldFire { state.onChange(immediate) }
            }, &context, watchPaths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.15, flags) else {
                retained.release()
                return
            }

            state.lock.lock()
            if state.stopped {
                state.lock.unlock()
                FSEventStreamRelease(stream)
                return
            }
            state.stream = stream
            state.lock.unlock()

            FSEventStreamSetDispatchQueue(stream, Self.eventQueue)
            // Catch edits made after the initial status scan and before the stream was ready.
            if FSEventStreamStart(stream) { state.onChange(false) }
        }
    }

    convenience init(repositories: [Repository], onChange: @escaping @Sendable () -> Void) {
        self.init(repositories: repositories, onChange: { _ in onChange() })
    }

    deinit {
        let state = self.state
        state.lock.lock()
        state.stopped = true
        let sources = state.sources
        state.sources = []
        let stream = state.stream
        state.stream = nil
        state.lock.unlock()

        for source in sources { source.cancel() }
        if let stream {
            let boxed = SendableStream(ref: stream)
            Self.lifecycleQueue.async {
                FSEventStreamStop(boxed.ref)
                FSEventStreamInvalidate(boxed.ref)
                FSEventStreamRelease(boxed.ref)
            }
        }
    }
}
