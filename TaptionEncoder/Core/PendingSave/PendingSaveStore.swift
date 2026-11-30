import Foundation

enum TaptionEncoderStorageLocations {
    static var documentsDirectoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var exportedVideosDirectoryURL: URL {
        documentsDirectoryURL
            .appendingPathComponent("Taption Encoder Outputs", isDirectory: true)
    }

    static var appSupportDirectoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TaptionEncoder", isDirectory: true)
    }

    /// Encoded files waiting to be saved can be gigabytes and must not go into the device backup. The folder is
    /// made here, because every writer asks for this URL before it creates anything in it.
    static var pendingEncodedVideosDirectoryURL: URL {
        var directoryURL = appSupportDirectoryURL
            .appendingPathComponent("PendingEncodedVideos", isDirectory: true)
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? directoryURL.setResourceValues(resourceValues)
        return directoryURL
    }

    static var pendingSaveManifestURL: URL {
        appSupportDirectoryURL
            .appendingPathComponent("pending-saves.json", isDirectory: false)
    }

    static var deviceCodecReportsDirectoryURL: URL {
        appSupportDirectoryURL
            .appendingPathComponent("DeviceCodecReports", isDirectory: true)
    }
}

protocol PendingSaveStoring: TaptionPendingSavePersisting {}

actor FilePendingSaveStore: PendingSaveStoring {
    static let shared = FilePendingSaveStore()

    private let fileURL: URL
    private let recoveryDirectoryURL: URL
    private let isRegularFile: (URL) throws -> Bool
    /// Files in the recovery folder last written before this moment, that no manifest entry names, are removed.
    /// `nil` keeps every file.
    private let orphanedOutputCutoff: Date?

    /// How far before the cutoff a file must have been written; absorbs clock changes.
    private static let orphanedOutputMargin: TimeInterval = 5 * 60

    init(fileURL: URL = FilePendingSaveStore.defaultFileURL(),
         recoveryDirectoryURL: URL = TaptionEncoderStorageLocations.pendingEncodedVideosDirectoryURL,
         isRegularFile: @escaping (URL) throws -> Bool = FilePendingSaveStore.isRegularFile,
         orphanedOutputCutoff: Date? = ProcessLaunchDate.current) {
        self.fileURL = fileURL
        self.recoveryDirectoryURL = recoveryDirectoryURL
        self.isRegularFile = isRegularFile
        self.orphanedOutputCutoff = orphanedOutputCutoff
    }

    static func isRegularFile(at url: URL) throws -> Bool {
        do { return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
        catch {
            let error = error as NSError
            if (error.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code))
                || (error.domain == NSPOSIXErrorDomain && error.code == 2) { return false }
            throw error
        }
    }

    func savePendingState(_ state: TaptionPendingSaveState) async throws {
        var states = try loadStoredStates()
        states.removeAll { $0.id == state.id }
        states.append(state)
        try writeStates(states.sorted { $0.createdAt < $1.createdAt })
        AppLogger.info(
            "Pending save state persisted",
            category: .saving,
            metadata: [
                "id": state.id.uuidString,
                "temporary": state.temporaryOutputURL.lastPathComponent
            ]
        )
    }

    func loadPendingStates() async throws -> [TaptionPendingSaveState] {
        var damage: Error?
        let states = try loadStoredStates(damage: &damage)
        // Nothing could be recovered from a damaged list, which the caller has to hear about.
        if let damage, states.isEmpty { throw damage }
        var recoveredCount = 0
        var missingCount = 0
        var validStates: [TaptionPendingSaveState] = []

        for state in states {
            if try isRegularFile(state.temporaryOutputURL) {
                validStates.append(state)
                continue
            }

            let recoveredURL = recoveryDirectoryURL
                .appendingPathComponent(state.temporaryOutputURL.lastPathComponent)
            if try isRegularFile(recoveredURL) {
                var recoveredState = state
                recoveredState.temporaryOutputURL = recoveredURL
                validStates.append(recoveredState)
                recoveredCount += 1
            } else {
                missingCount += 1
            }
        }

        validStates.sort { $0.createdAt < $1.createdAt }
        removeOrphanedOutputs(namedBy: states)

        if recoveredCount > 0 || missingCount > 0 {
            try writeStates(validStates)
            AppLogger.warning(
                "Pending save manifest was reconciled with temporary outputs",
                category: .saving,
                metadata: [
                    "stored": "\(states.count)",
                    "valid": "\(validStates.count)",
                    "recovered": "\(recoveredCount)",
                    "missing": "\(missingCount)"
                ]
            )
        }

        return validStates
    }

    /// The manifest entry is written only after an encode ends, so a kill or jetsam mid-encode (or a failed delete
    /// after a save) leaves a file in the recovery folder that nothing points at. It can be gigabytes and the user
    /// cannot see it. Only files from an earlier launch go; one written by this launch may be a running encode.
    private func removeOrphanedOutputs(namedBy states: [TaptionPendingSaveState]) {
        // A list that could not be read may have named any of these files.
        guard let orphanedOutputCutoff,
              !FileManager.default.fileExists(atPath: damagedListURL.path) else { return }
        let limit = orphanedOutputCutoff.addingTimeInterval(-Self.orphanedOutputMargin)
        let referenced = Set(states.map { $0.temporaryOutputURL.lastPathComponent })
        let manifestName = fileURL.lastPathComponent
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: recoveryDirectoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var removed = 0
        for file in files where file.lastPathComponent != manifestName && !referenced.contains(file.lastPathComponent) {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate, modified < limit else { continue }
            if (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
        }
        if removed > 0 {
            AppLogger.warning("Removed encoded outputs no pending save pointed at",
                              category: .saving, metadata: ["removed": "\(removed)"])
        }
    }

    func removePendingState(id: UUID) async throws {
        var states = try loadStoredStates()
        states.removeAll { $0.id == id }
        try writeStates(states)
        AppLogger.info(
            "Pending save state removed",
            category: .saving,
            metadata: ["id": id.uuidString]
        )
    }

    private func loadStoredStates() throws -> [TaptionPendingSaveState] {
        var damage: Error?
        return try loadStoredStates(damage: &damage)
    }

    private func loadStoredStates(damage: inout Error?) throws -> [TaptionPendingSaveState] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }

        // A file that cannot be read at all (the device is locked, the disk fails) still throws.
        let data = try Data(contentsOf: fileURL)
        do {
            return try JSONDecoder.taptionPendingSaveDecoder.decode([TaptionPendingSaveState].self, from: data)
        } catch {
            damage = error
            return try replaceDamagedList(data, error: error)
        }
    }

    private var damagedListURL: URL {
        fileURL.appendingPathExtension("damaged")
    }

    /// A list that cannot be decoded must not stay: every later save would fail, and a failed save removes the video
    /// just converted. The file is set aside, and the entries that still decode make the new list.
    private func replaceDamagedList(_ data: Data, error: Error) throws -> [TaptionPendingSaveState] {
        let entries = (try? JSONSerialization.jsonObject(with: data)) as? [Any] ?? []
        let readable = entries.compactMap { entry -> TaptionPendingSaveState? in
            guard JSONSerialization.isValidJSONObject(entry),
                  let entryData = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
            return try? JSONDecoder.taptionPendingSaveDecoder.decode(TaptionPendingSaveState.self, from: entryData)
        }
        try? FileManager.default.removeItem(at: damagedListURL)
        try FileManager.default.moveItem(at: fileURL, to: damagedListURL)
        try writeStates(readable)
        AppLogger.error(
            "Pending save list was damaged and has been set aside",
            category: .saving,
            metadata: ["error": error.localizedDescription, "recovered": "\(readable.count)"]
        )
        return readable
    }

    private func writeStates(_ states: [TaptionPendingSaveState]) throws {
        let directoryURL = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder.taptionPendingSaveEncoder.encode(states)
        try data.write(to: fileURL, options: [.atomic])
    }

    private static func defaultFileURL() -> URL {
        TaptionEncoderStorageLocations.pendingSaveManifestURL
    }
}

actor FakePendingSaveStore: PendingSaveStoring {
    static let shared = FakePendingSaveStore()

    private var states: [TaptionPendingSaveState] = []

    func savePendingState(_ state: TaptionPendingSaveState) async throws {
        states.removeAll { $0.id == state.id }
        states.append(state)
    }

    func loadPendingStates() async throws -> [TaptionPendingSaveState] {
        states
    }

    func removePendingState(id: UUID) async throws {
        states.removeAll { $0.id == id }
    }
}

private extension JSONEncoder {
    static let taptionPendingSaveEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

private extension JSONDecoder {
    static let taptionPendingSaveDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// When this process started, so files an earlier launch left behind can be told from ones this launch is writing.
enum ProcessLaunchDate {
    static let current: Date? = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }()
}
