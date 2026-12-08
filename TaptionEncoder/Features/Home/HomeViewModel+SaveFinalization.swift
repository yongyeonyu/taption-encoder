import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

@MainActor
extension HomeViewModel {
    func finalizeSave(
        for state: TaptionPendingSaveState,
        conflictResolution: PendingSaveConflictResolution = .prompt
    ) async throws -> URL {
        let fileManager = FileManager.default
        let usesFolderBatchNaming = folderBatch?.sourceKind == .folder
        guard fileManager.fileExists(atPath: state.temporaryOutputURL.path) else {
            AppLogger.error(
                "Final save failed because temporary output is missing",
                category: .saving,
                metadata: ["temporary": state.temporaryOutputURL.lastPathComponent]
            )
            throw TaptionVideoCoreError.finalSaveFailed("The temporary H.265 output is missing. Please encode again.")
        }

        switch state.saveDestination {
        case .sourceFolder:
            guard var finalOutputURL = state.finalOutputURL else {
                AppLogger.error("Final save failed because final output path is missing", category: .saving)
                throw TaptionVideoCoreError.finalSaveFailed("The final output path is missing.")
            }
            let securityScopedURL = pendingSaveAccessURLs[state.id]
                ?? resolveSecurityScopedAccessURL(from: state.accessBookmarkData)
            let hasActiveSecurityScope = securityScopedURL.map(hasActiveSecurityScopedAccess(for:)) ?? false
            let didStartSecurityScope = hasActiveSecurityScope
                ? false
                : (securityScopedURL?.startAccessingSecurityScopedResource() ?? false)
            defer {
                if didStartSecurityScope {
                    securityScopedURL?.stopAccessingSecurityScopedResource()
                }
            }
            AppLogger.info(
                "Writing final output to source folder",
                category: .saving,
                metadata: [
                    "temporary": state.temporaryOutputURL.lastPathComponent,
                    "final": finalOutputURL.lastPathComponent,
                    "securityScope": "\(hasActiveSecurityScope || didStartSecurityScope)"
                ]
            )
            try fileManager.createDirectory(
                at: finalOutputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if fileManager.fileExists(atPath: finalOutputURL.path) {
                switch conflictResolution {
                case .prompt:
                    AppLogger.warning(
                        "Final save destination already exists",
                        category: .saving,
                        metadata: ["final": finalOutputURL.lastPathComponent]
                    )
                    throw TaptionFinalSaveConflictError.destinationAlreadyExists(finalOutputURL)
                case .overwrite:
                    AppLogger.info(
                        "Overwriting existing final output",
                        category: .saving,
                        metadata: ["final": finalOutputURL.lastPathComponent]
                    )
                    finalOutputURL = try overwriteFinalOutputOrSaveUnique(
                        temporaryURL: state.temporaryOutputURL,
                        destinationURL: finalOutputURL,
                        fileManager: fileManager
                    )
                    return finalOutputURL
                case .saveAsUnique:
                    let uniqueURL = uniqueDestinationURL(
                        preferred: finalOutputURL,
                        fileManager: fileManager,
                        usesParenthesizedCounter: usesFolderBatchNaming
                    )
                    AppLogger.info(
                        "Saving final output with unique name",
                        category: .saving,
                        metadata: [
                            "original": finalOutputURL.lastPathComponent,
                            "unique": uniqueURL.lastPathComponent
                        ]
                    )
                    finalOutputURL = uniqueURL
                }
            }
            do {
                let writeResult = try writeFinalOutputFastPath(
                    temporaryURL: state.temporaryOutputURL,
                    destinationURL: finalOutputURL,
                    fileManager: fileManager
                )
                finalOutputURL = writeResult.url
            } catch where TaptionFinalSaveConflictError.isDestinationAlreadyExistsError(error) {
                AppLogger.warning(
                    "Final save write collided with an existing destination",
                    category: .saving,
                    metadata: [
                        "temporary": state.temporaryOutputURL.lastPathComponent,
                        "final": finalOutputURL.lastPathComponent,
                        "resolution": "\(conflictResolution)"
                    ]
                )
                switch conflictResolution {
                case .prompt:
                    throw TaptionFinalSaveConflictError.destinationAlreadyExists(finalOutputURL)
                case .overwrite:
                    finalOutputURL = try overwriteFinalOutputOrSaveUnique(
                        temporaryURL: state.temporaryOutputURL,
                        destinationURL: finalOutputURL,
                        fileManager: fileManager
                    )
                case .saveAsUnique:
                    let uniqueURL = uniqueDestinationURL(
                        preferred: finalOutputURL,
                        fileManager: fileManager,
                        usesParenthesizedCounter: usesFolderBatchNaming
                    )
                    let writeResult = try writeFinalOutputFastPath(
                        temporaryURL: state.temporaryOutputURL,
                        destinationURL: uniqueURL,
                        fileManager: fileManager
                    )
                    finalOutputURL = writeResult.url
                }
            }
            return finalOutputURL
        case .photosLibrary:
            AppLogger.info(
                "Saving final output to Photos",
                category: .saving,
                metadata: ["temporary": state.temporaryOutputURL.lastPathComponent]
            )
            try await saveVideoToPhotos(state.temporaryOutputURL)
            return state.finalOutputURL ?? state.temporaryOutputURL
        case .temporaryOnly:
            AppLogger.info(
                "Final output remains in temporary storage",
                category: .saving,
                metadata: ["temporary": state.temporaryOutputURL.lastPathComponent]
            )
            return state.temporaryOutputURL
        }
    }

    private func uniqueDestinationURL(
        preferred url: URL,
        fileManager: FileManager,
        usesParenthesizedCounter: Bool = false
    ) -> URL {
        let directoryURL = url.deletingLastPathComponent()
        let baseName = url.deletingPathExtension().lastPathComponent
        let pathExtension = url.pathExtension

        for index in 2...999 {
            let numberedBaseName = usesParenthesizedCounter
                ? "\(baseName) (\(index))"
                : "\(baseName) \(index)"
            let candidate = directoryURL
                .appendingPathComponent(numberedBaseName)
                .appendingPathExtension(pathExtension)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        return directoryURL
            .appendingPathComponent("\(baseName) \(UUID().uuidString.prefix(8))")
            .appendingPathExtension(pathExtension)
    }

    private func writeFinalOutputFastPath(
        temporaryURL: URL,
        destinationURL: URL,
        fileManager: FileManager
    ) throws -> (url: URL, method: String) {
        let startedAt = Date()
        do {
            try fileManager.moveItem(at: temporaryURL, to: destinationURL)
            AppLogger.info(
                "Final output moved to destination",
                category: .saving,
                metadata: [
                    "final": destinationURL.lastPathComponent,
                    "method": "move",
                    "elapsedMs": TaptionEncodingPerformanceTrace.milliseconds(Date().timeIntervalSince(startedAt))
                ]
            )
            return (destinationURL, "move")
        } catch {
            AppLogger.warning(
                "Final output move fast path failed; falling back to copy",
                category: .saving,
                metadata: [
                    "final": destinationURL.lastPathComponent,
                    "error": error.localizedDescription
                ]
            )
            try fileManager.copyItem(at: temporaryURL, to: destinationURL)
            AppLogger.info(
                "Final output copied to destination",
                category: .saving,
                metadata: [
                    "final": destinationURL.lastPathComponent,
                    "method": "copy_after_move_fallback",
                    "elapsedMs": TaptionEncodingPerformanceTrace.milliseconds(Date().timeIntervalSince(startedAt))
                ]
            )
            return (destinationURL, "copy_after_move_fallback")
        }
    }

    private func overwriteFinalOutputOrSaveUnique(
        temporaryURL: URL,
        destinationURL: URL,
        fileManager: FileManager
    ) throws -> URL {
        let startedAt = Date()
        do {
            let resultingURL = try fileManager.replaceItemAt(
                destinationURL,
                withItemAt: temporaryURL,
                backupItemName: nil,
                options: []
            )
            AppLogger.info(
                "Existing final output replaced",
                category: .saving,
                metadata: [
                    "final": destinationURL.lastPathComponent,
                    "method": "replace",
                    "elapsedMs": TaptionEncodingPerformanceTrace.milliseconds(Date().timeIntervalSince(startedAt))
                ]
            )
            return resultingURL ?? destinationURL
        } catch where isFileProviderWritePermissionDenied(error) {
            let uniqueURL = uniqueDestinationURL(
                preferred: destinationURL,
                fileManager: fileManager
            )
            AppLogger.warning(
                "Overwrite was denied by the file provider; saving with a unique name",
                category: .saving,
                metadata: [
                    "original": destinationURL.lastPathComponent,
                    "unique": uniqueURL.lastPathComponent
                ]
            )
            try fileManager.copyItem(at: temporaryURL, to: uniqueURL)
            AppLogger.info(
                "Final output copied after replace denial",
                category: .saving,
                metadata: [
                    "final": uniqueURL.lastPathComponent,
                    "method": "copy_after_replace_denied",
                    "elapsedMs": TaptionEncodingPerformanceTrace.milliseconds(Date().timeIntervalSince(startedAt))
                ]
            )
            return uniqueURL
        }
    }

    func isFileProviderWritePermissionDenied(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            let cocoaCode = CocoaError.Code(rawValue: nsError.code)
            if cocoaCode == .fileWriteNoPermission || cocoaCode == .fileReadNoPermission {
                return true
            }
        }

        let permissionDeniedPOSIXCodes = [
            Int(POSIXErrorCode.EPERM.rawValue),
            Int(POSIXErrorCode.EACCES.rawValue)
        ]
        if nsError.domain == NSPOSIXErrorDomain,
           permissionDeniedPOSIXCodes.contains(nsError.code) {
            return true
        }

        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isFileProviderWritePermissionDenied(underlying)
        }

        return false
    }

    private func saveVideoToPhotos(_ videoURL: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                AppLogger.info(
                    "Photos save authorization completed",
                    category: .saving,
                    metadata: ["status": "\(status.rawValue)"]
                )
                guard status == .authorized || status == .limited else {
                    continuation.resume(throwing: TaptionVideoCoreError.finalSaveFailed(
                        "Photos save permission was not granted."
                    ))
                    return
                }

                PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = false
                    request.addResource(with: .video, fileURL: videoURL, options: options)
                } completionHandler: { isSuccess, error in
                    if let error {
                        AppLogger.error(
                            "Photos save failed",
                            category: .saving,
                            metadata: ["error": error.localizedDescription]
                        )
                        ProductAnalytics.featureUsed("save", "photos", result: "fail")
                        continuation.resume(throwing: error)
                    } else if isSuccess {
                        AppLogger.info("Photos save completed", category: .saving)
                        let bytes = (try? videoURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { Int64($0) }
                        ProductAnalytics.featureUsed("save", "photos", attributes: [
                            "size_bucket": ProductAnalytics.sizeBucket(bytes: bytes)
                        ])
                        continuation.resume()
                    } else {
                        AppLogger.error("Photos did not save the encoded video", category: .saving)
                        ProductAnalytics.featureUsed("save", "photos", result: "fail")
                        continuation.resume(throwing: TaptionVideoCoreError.finalSaveFailed(
                            "Photos did not save the encoded video."
                        ))
                    }
                }
            }
        }
    }

    func makePendingSaveJob(from state: TaptionPendingSaveState) -> PendingSaveJob {
        let sourceName = state.finalOutputURL?.lastPathComponent
            ?? state.temporaryOutputURL.lastPathComponent
        return PendingSaveJob(sourceName: sourceName, state: state)
    }

    func restorablePendingStates(
        _ states: [TaptionPendingSaveState]
    ) -> [TaptionPendingSaveState] {
        states
    }

    func pendingSaveStateWithAccessBookmark(
        _ state: TaptionPendingSaveState,
        source: HomeSelectedSource
    ) async -> TaptionPendingSaveState {
        var updatedState = state
        guard source.kind != .photos else {
            return updatedState
        }
        if updatedState.accessBookmarkData == nil {
            let bookmarkURL = securityBookmarkSourceURL(for: source)
            updatedState.accessBookmarkData = makeSecurityScopedBookmarkData(for: bookmarkURL)
        }

        do {
            try await environment.pendingSaveStore.savePendingState(updatedState)
        } catch {
            AppLogger.error(
                "Failed to persist pending save state with access bookmark",
                category: .saving,
                metadata: [
                    "source": source.displayName,
                    "error": error.localizedDescription
                ]
            )
        }

        return updatedState
    }

    private func securityBookmarkSourceURL(for source: HomeSelectedSource) -> URL {
        if source.kind == .folder,
           let folderURL = folderBatch?.folderURL {
            return folderURL
        }
        if source.kind == .files {
            return source.url.deletingLastPathComponent()
        }
        return source.url
    }

    func makeSecurityScopedBookmarkData(for url: URL) -> Data? {
        do {
            let data = try url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            AppLogger.info(
                "Access bookmark created",
                category: .fileImport,
                metadata: ["name": url.lastPathComponent]
            )
            return data
        } catch {
            AppLogger.warning(
                "Access bookmark creation failed",
                category: .fileImport,
                metadata: [
                    "name": url.lastPathComponent,
                    "error": error.localizedDescription
                ]
            )
            return nil
        }
    }

    func resolveSecurityScopedAccessURL(from bookmarkData: Data?, withoutUI: Bool = false) -> URL? {
        guard let bookmarkData else {
            return nil
        }

        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: withoutUI ? [.withoutUI] : [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            AppLogger.info(
                "Access bookmark resolved",
                category: .fileImport,
                metadata: [
                    "name": url.lastPathComponent,
                    "isStale": "\(isStale)"
                ]
            )
            return url
        } catch {
            AppLogger.warning(
                "Access bookmark resolve failed",
                category: .fileImport,
                metadata: ["error": error.localizedDescription]
            )
            return nil
        }
    }

    func removeTemporaryOutput(for state: TaptionPendingSaveState) throws {
        guard FileManager.default.fileExists(atPath: state.temporaryOutputURL.path) else {
            return
        }
        try FileManager.default.removeItem(at: state.temporaryOutputURL)
        AppLogger.info(
            "Temporary encoded output removed after save",
            category: .saving,
            metadata: ["temporary": state.temporaryOutputURL.lastPathComponent]
        )
    }
}
