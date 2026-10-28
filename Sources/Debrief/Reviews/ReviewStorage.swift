import Foundation
import DebriefControl

struct RetentionPolicy: Codable, Equatable, Sendable {
    var imageDays: Int? = nil
    var textDays: Int? = nil

    func validate() throws {
        guard [imageDays, textDays].allSatisfy({ $0 == nil || (1...36500).contains($0!) }) else {
            throw ControlError("Retention must be never or 1–36500 days.")
        }
    }
}

enum StorageScope: String, Codable, CaseIterable, Sendable { case images, text }

struct StorageFilter: Sendable {
    let scope: StorageScope
    var reviewID: String? = nil
    var repository: String? = nil
    var olderThanDays: Int? = nil
}

struct StorageEntry: Encodable, Identifiable, Sendable {
    let id: String
    let title: String
    let repository: String
    let repositoryName: String
    let createdAt: String
    let revision: Int
    let textBytes: Int64
    let imageBytes: Int64
    let imageCount: Int
    var totalBytes: Int64 { textBytes + imageBytes }
}

struct StorageInventory: Sendable {
    let policy: RetentionPolicy
    let entries: [StorageEntry]
    let pendingBytes: Int64
    var textBytes: Int64 { entries.reduce(0) { $0 + $1.textBytes } }
    var imageBytes: Int64 { entries.reduce(0) { $0 + $1.imageBytes } }
}

struct StoragePlan: Sendable {
    struct ReviewRemoval: Sendable { let id: String; let revision: Int; let bytes: Int64; let images: Int }
    struct ImageRemoval: Sendable { let reviewID: String; let revision: Int; let names: [String]; let bytes: Int64 }
    let id: String
    let date: Date
    let filter: StorageFilter?
    let policy: RetentionPolicy?
    let reviews: [ReviewRemoval]
    let images: [ImageRemoval]
    let pending: [String]
    let pendingBytes: Int64
    var imageCount: Int { reviews.reduce(0) { $0 + $1.images } + images.reduce(0) { $0 + $1.names.count } }
    var bytes: Int64 { reviews.reduce(0) { $0 + $1.bytes } + images.reduce(0) { $0 + $1.bytes } + pendingBytes }
    var isEmpty: Bool { reviews.isEmpty && images.isEmpty && pending.isEmpty }
    var summary: JSONValue {
        .object(["planID": .string(id), "reviewCount": .number(Double(reviews.count)), "imageCount": .number(Double(imageCount)),
                 "bytes": .number(Double(bytes)), "pendingCount": .number(Double(pending.count)),
                 "reviewIDs": .array(reviews.prefix(128).map { .string($0.id) })])
    }
}

struct StorageReport: Encodable, Sendable {
    var removedReviewIDs: [String] = []
    var imageReviewIDs: [String] = []
    var removedImages = 0
    var removedBytes: Int64 = 0
    var errors: [String] = []
}

extension ReviewLibrary {
    func retention() throws -> RetentionPolicy {
        let url = directory.deletingLastPathComponent().appendingPathComponent("retention.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return RetentionPolicy() }
        let value = try JSONDecoder().decode(RetentionPolicy.self, from: Data(contentsOf: url))
        try value.validate()
        return value
    }

    func setRetention(_ policy: RetentionPolicy) throws {
        try policy.validate()
        let parent = directory.deletingLastPathComponent()
        try ControlPaths.preparePrivateDirectory(parent)
        try write(JSONEncoder().encode(policy), to: parent.appendingPathComponent("retention.json"))
    }

    func storageInventory() throws -> StorageInventory {
        var entries: [StorageEntry] = []
        for id in try reviewDirectories() where !busy.contains(id) {
            let record = try? load(id)
            let files = try storageFiles(root(id))
            let images = files.filter { $0.path.hasPrefix("Evidence/") }
            let total = files.reduce(Int64(0)) { $0 + $1.bytes }
            let imageBytes = images.reduce(Int64(0)) { $0 + $1.bytes }
            entries.append(StorageEntry(id: id, title: record?.title ?? "Unreadable review", repository: record?.repository ?? "", repositoryName: record?.repositoryName ?? "Unknown",
                                        createdAt: record?.createdAt ?? "Unknown", revision: record?.revision ?? -1, textBytes: total - imageBytes,
                                        imageBytes: imageBytes, imageCount: images.count))
        }
        let pending = try pendingDirectories()
        let pendingBytes = try pending.reduce(Int64(0)) { $0 + (try storageFiles(directory.appendingPathComponent($1))).reduce(0) { $0 + $1.bytes } }
        return StorageInventory(policy: try retention(), entries: entries.sorted { $0.createdAt > $1.createdAt }, pendingBytes: pendingBytes)
    }

    func purgePlan(_ filter: StorageFilter, now: Date = Date()) throws -> StoragePlan {
        if let id = filter.reviewID { try identifier(id) }
        if let days = filter.olderThanDays, !(1...36500).contains(days) { throw ControlError("Age must be 1–36500 days.") }
        if let id = filter.reviewID, busy.contains(id) { throw ControlError("This review is still being captured. Retry after capture finishes.") }
        return try makeStoragePlan(filter: filter, policy: nil, now: now)
    }

    func cleanupPlan(policy: RetentionPolicy? = nil, now: Date = Date()) throws -> StoragePlan {
        let value = try policy ?? retention()
        try value.validate()
        return try makeStoragePlan(filter: nil, policy: value, now: now)
    }

    /// Rechecks the exact preview before deleting app-owned files. No repository paths are written.
    func applyStoragePlan(_ plan: StoragePlan) throws -> StorageReport {
        let current = try makeStoragePlan(filter: plan.filter, policy: plan.policy, now: plan.date)
        guard current.id == plan.id else { throw ControlError("Storage changed after the preview. Preview the purge again.") }
        var report = StorageReport()
        for removal in current.reviews {
            let target = directory.appendingPathComponent("PendingDelete-" + UUID().uuidString)
            do {
                // Removing the authoritative ID first prevents a partial deletion from resurfacing as a review.
                try FileManager.default.moveItem(at: root(removal.id), to: target)
                if cached?.id == removal.id { cached = nil }
                report.removedReviewIDs.append(removal.id)
                try FileManager.default.removeItem(at: target)
                report.removedBytes += removal.bytes
                report.removedImages += removal.images
            } catch { report.errors.append("Review \(removal.id): \(error.localizedDescription)") }
        }
        for removal in current.images {
            do {
                var record = try load(removal.reviewID)
                let paths = Set(removal.names)
                var changed = false
                let date = ISO8601DateFormatter().string(from: plan.date)
                for index in record.evidence.indices where paths.contains(record.evidence[index].relativePath) && record.evidence[index].purgedAt == nil {
                    record.evidence[index].purgedAt = date
                    changed = true
                }
                if changed { record.revision += 1; try persist(record) }
                // Metadata is committed first. Files left by an interruption remain visible to storage usage and the next image purge.
                report.imageReviewIDs.append(record.id)
                for path in removal.names {
                    let url = root(record.id).appendingPathComponent(path)
                    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                }
                report.removedImages += removal.names.count
                report.removedBytes += removal.bytes
            } catch { report.errors.append("Images for \(removal.reviewID): \(error.localizedDescription)") }
        }
        for name in current.pending {
            do {
                let url = directory.appendingPathComponent(name)
                let bytes = try storageFiles(url).reduce(Int64(0)) { $0 + $1.bytes }
                try FileManager.default.removeItem(at: url)
                report.removedBytes += bytes
            } catch { report.errors.append("Pending cleanup: \(error.localizedDescription)") }
        }
        if !report.removedReviewIDs.isEmpty {
            do { try pruneReviewLifecycles() }
            catch { report.errors.append("Review states: \(error.localizedDescription)") }
        }
        return report
    }

    private func makeStoragePlan(filter: StorageFilter?, policy: RetentionPolicy?, now: Date) throws -> StoragePlan {
        var reviews: [StoragePlan.ReviewRemoval] = []
        var images: [StoragePlan.ImageRemoval] = []
        let formatter = ISO8601DateFormatter()
        let cutoff: (Int?) -> Date? = { $0.map { now.addingTimeInterval(-Double($0) * 86400) } }
        let candidates = filter != nil || policy?.imageDays != nil || policy?.textDays != nil ? try reviewDirectories() : []
        for id in candidates where !busy.contains(id) {
            if let selected = filter?.reviewID, selected != id { continue }
            guard let record = try? load(id) else {
                // Explicit whole-review purges can remove corrupt metadata as well.
                if filter?.scope == .text && filter?.repository == nil && filter?.olderThanDays == nil {
                    let files = try storageFiles(root(id))
                    reviews.append(.init(id: id, revision: -1, bytes: files.reduce(0) { $0 + $1.bytes }, images: files.filter { $0.path.hasPrefix("Evidence/") }.count))
                }
                continue
            }
            if let repository = filter?.repository, record.repository != repository { continue }
            let files = try storageFiles(root(id))
            let imageFiles = files.filter { $0.path.hasPrefix("Evidence/") }
            let textDate = formatter.date(from: record.createdAt)
            let textCutoff = cutoff(filter?.scope == .text ? filter?.olderThanDays : policy?.textDays)
            let deleteText = filter?.scope == .text
                ? (textCutoff == nil || textDate.map { $0 <= textCutoff! } == true)
                : (textCutoff != nil && textDate.map { $0 <= textCutoff! } == true)
            if deleteText {
                reviews.append(.init(id: id, revision: record.revision, bytes: files.reduce(0) { $0 + $1.bytes }, images: imageFiles.count))
                continue
            }
            let imageCutoff = cutoff(filter?.scope == .images ? filter?.olderThanDays : policy?.imageDays)
            let evidence = Dictionary(uniqueKeysWithValues: record.evidence.map { ($0.relativePath, $0) })
            guard filter?.scope == .images || imageCutoff != nil || imageFiles.contains(where: { evidence[$0.path]?.purgedAt != nil }) else { continue }
            let expired = imageFiles.filter { file in
                let imported = evidence[file.path]?.importedAt.flatMap(formatter.date(from:)) ?? file.date
                return evidence[file.path]?.purgedAt != nil || (filter?.scope == .images && imageCutoff == nil) || imageCutoff.map { imported <= $0 } == true
            }
            if !expired.isEmpty { images.append(.init(reviewID: id, revision: record.revision, names: expired.map(\.path).sorted(), bytes: expired.reduce(0) { $0 + $1.bytes })) }
        }
        let pending = try pendingDirectories()
        let pendingBytes = try pending.reduce(Int64(0)) { $0 + (try storageFiles(directory.appendingPathComponent($1))).reduce(0) { $0 + $1.bytes } }
        let keys = reviews.map { ($0.id, "text:\($0.revision):\($0.bytes)") } + images.map { ($0.reviewID, "images:\($0.revision):\($0.bytes):" + $0.names.joined(separator: ",")) } + pending.map { ($0, "pending") }
        return StoragePlan(id: ReviewText.fingerprint(keys), date: now, filter: filter, policy: policy, reviews: reviews, images: images, pending: pending, pendingBytes: pendingBytes)
    }

    private func reviewDirectories() throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).compactMap { url in
            guard (try? identifier(url.lastPathComponent)) != nil,
                  (try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory else { return nil }
            return url.lastPathComponent
        }.sorted()
    }

    private func pendingDirectories() throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).compactMap { url in
            let name = url.lastPathComponent
            guard name.hasPrefix("PendingDelete-"), UUID(uuidString: String(name.dropFirst(14))) != nil,
                  (try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory else { return nil }
            return name
        }.sorted()
    }

    private struct StoredFile { let path: String; let bytes: Int64; let date: Date }
    private func storageFiles(_ root: URL, prefix: String = "") throws -> [StoredFile] {
        var result: [StoredFile] = []
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let path = prefix + url.lastPathComponent
            if attributes[.type] as? FileAttributeType == .typeDirectory {
                result += try storageFiles(url, prefix: path + "/")
            } else {
                result.append(StoredFile(path: path, bytes: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                                         date: attributes[.creationDate] as? Date ?? attributes[.modificationDate] as? Date ?? .distantFuture))
            }
        }
        return result
    }
}
