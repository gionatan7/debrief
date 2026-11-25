import Foundation
import Observation
import Sparkle
import DebriefControl

@MainActor @Observable
final class AppUpdates {
    private(set) var canCheck = false
    private(set) var isAvailable = false
    var checksAutomatically = false {
        didSet {
            if updater?.automaticallyChecksForUpdates != checksAutomatically {
                updater?.automaticallyChecksForUpdates = checksAutomatically
            }
        }
    }

    @ObservationIgnored private var updater: SPUUpdater?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    func start() {
        guard updater == nil, Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        let driver = SPUStandardUserDriver(hostBundle: .main, delegate: nil)
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: nil)
        do {
            try updater.start()
        } catch {
            DiagnosticLog.shared.error("updates.start_failed", fields: ["code": String((error as NSError).code)])
            return
        }
        self.updater = updater
        isAvailable = true
        checksAutomatically = updater.automaticallyChecksForUpdates
        observation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.canCheck = self?.updater?.canCheckForUpdates == true }
        }
    }

    func check() { updater?.checkForUpdates() }
}
