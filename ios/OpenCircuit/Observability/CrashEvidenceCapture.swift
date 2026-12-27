import Foundation
import MetricKit

/// Decision 128a: the app's one MetricKit subscriber, held for the life of the process and added in
/// `didFinishLaunching` on every launch, background launches included.
///
/// iOS calls the two `didReceive` methods on a background queue; the past payloads are read on this
/// type's own utility queue. Only `MXMetricManager.shared.add(_:)` runs on the main thread, and nothing
/// here can throw into or wait inside a launch. Nothing is sent anywhere: the store is a local file that
/// leaves the phone only inside a diagnostics export the person sends.
///
/// The deployment target is iOS 17, so this uses the `MX…` classes. The iOS 27 SDK marks them
/// `API_TO_BE_DEPRECATED` (soft: no warning), and their replacements (`MetricManager`,
/// `DiagnosticReport`) need iOS 27.
final class CrashEvidenceCapture: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = CrashEvidenceCapture(store: .shared)

    private let store: CrashEvidenceStore
    private let queue = DispatchQueue(label: "com.opencircuit.crash-evidence", qos: .utility)
    private let lock = NSLock()
    private var started = false

    init(store: CrashEvidenceStore) {
        self.store = store
    }

    /// Adds the subscriber once per process, then takes `pastDiagnosticPayloads` and `pastPayloads`
    /// off the main thread. The store skips any payload it already holds.
    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        MXMetricManager.shared.add(self)
        queue.async { [self] in
            let manager = MXMetricManager.shared
            take(diagnostics: manager.pastDiagnosticPayloads, metrics: manager.pastPayloads)
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        take(diagnostics: payloads, metrics: [])
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        take(diagnostics: [], metrics: payloads)
    }

    /// One inner array per diagnostic payload: the store remembers each payload it took (decision 128k).
    private func take(diagnostics: [MXDiagnosticPayload], metrics: [MXMetricPayload]) {
        let crashPayloads = diagnostics.map(MetricKitAdapter.crashes(in:)).filter { !$0.isEmpty }
        let exits = metrics.compactMap(MetricKitAdapter.exits(in:))
        guard !crashPayloads.isEmpty || !exits.isEmpty else { return }
        store.ingest(crashPayloads: crashPayloads, exits: exits)
    }
}

/// The thin adapter of decision 128g: `MX…` objects can't be built in a test, so this turns them into
/// plain values and everything after it is tested with synthetic ones. It reads only the fields
/// decision 128b and 128c keep. Of an Objective-C exception reason it reads the name and the class,
/// never the message; it never reads the virtual memory region text; and the version and build are
/// the diagnostic's own, never the running app's.
enum MetricKitAdapter {
    static func crashes(in payload: MXDiagnosticPayload) -> [CrashReportValues] {
        (payload.crashDiagnostics ?? []).enumerated().map { ordinal, crash in
            CrashReportValues(
                ordinal: ordinal,
                windowStart: payload.timeStampBegin,
                windowEnd: payload.timeStampEnd,
                appVersion: crash.applicationVersion,
                appBuild: crash.metaData.applicationBuildVersion,
                osVersion: crash.metaData.osVersion,
                exceptionType: crash.exceptionType?.intValue,
                exceptionCode: crash.exceptionCode?.uint64Value,
                signal: crash.signal?.intValue,
                terminationReason: crash.terminationReason,
                objcExceptionName: crash.exceptionReason?.exceptionName,
                objcExceptionClass: crash.exceptionReason?.className,
                callStackJSON: crash.callStackTree.jsonRepresentation())
        }
    }

    static func exits(in payload: MXMetricPayload) -> ExitReportValues? {
        guard let metric = payload.applicationExitMetrics else { return nil }
        let background = metric.backgroundExitData
        let foreground = metric.foregroundExitData
        return ExitReportValues(
            windowStart: payload.timeStampBegin,
            windowEnd: payload.timeStampEnd,
            appVersion: payload.latestApplicationVersion,
            appBuild: payload.metaData?.applicationBuildVersion,
            includesMultipleVersions: payload.includesMultipleApplicationVersions,
            background: [
                .memoryLimit: background.cumulativeMemoryResourceLimitExitCount,
                .memoryPressure: background.cumulativeMemoryPressureExitCount,
                .cpuLimit: background.cumulativeCPUResourceLimitExitCount,
                .watchdog: background.cumulativeAppWatchdogExitCount,
                .suspendedWithLockedFile: background.cumulativeSuspendedWithLockedFileExitCount,
                .backgroundTaskTimeout: background.cumulativeBackgroundTaskAssertionTimeoutExitCount,
                .badAccess: background.cumulativeBadAccessExitCount,
                .abnormal: background.cumulativeAbnormalExitCount,
                .illegalInstruction: background.cumulativeIllegalInstructionExitCount,
                .normal: background.cumulativeNormalAppExitCount,
            ],
            foreground: [
                .memoryLimit: foreground.cumulativeMemoryResourceLimitExitCount,
                .watchdog: foreground.cumulativeAppWatchdogExitCount,
                .badAccess: foreground.cumulativeBadAccessExitCount,
                .abnormal: foreground.cumulativeAbnormalExitCount,
                .illegalInstruction: foreground.cumulativeIllegalInstructionExitCount,
                .normal: foreground.cumulativeNormalAppExitCount,
            ])
    }
}
