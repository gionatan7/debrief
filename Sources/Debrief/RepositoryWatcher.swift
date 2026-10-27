// FSEvents watches selected workspace repositories without polling Git at idle.
import Foundation
import CoreServices

final class RepositoryWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let onChange: @Sendable () -> Void
    private let excluded: Set<String> = ["node_modules", "runtime", "Build", "build", "dist", "vendor", "target"]

    init(repositories: [Repository], onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        let paths = Set(repositories.flatMap { [$0.directory, $0.gitDirectory] }.filter { !$0.isEmpty })
        guard !paths.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, info, count, rawPaths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<RepositoryWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            for index in 0..<count {
                let path = String(cString: paths[index])
                if !watcher.excluded.isDisjoint(with: path.split(separator: "/").map(String.init)) { continue }
                watcher.onChange()
                break
            }
        }, &context, Array(paths) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.7,
        FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
