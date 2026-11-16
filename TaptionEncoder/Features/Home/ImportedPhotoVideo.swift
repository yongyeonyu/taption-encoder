import CoreTransferable
import Foundation
import UniformTypeIdentifiers

struct ImportedPhotoVideo: Transferable {
    var url: URL
    var displayName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { video in
            SentTransferredFile(video.url)
        } importing: { received in
            let directoryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(PhotoImportStorage.photoImportsFolderName, isDirectory: true)
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )

            let sourceName = received.file.lastPathComponent.isEmpty
                ? "PhotosVideo.mov"
                : received.file.lastPathComponent
            let destinationURL = directoryURL
                .appendingPathComponent(UUID().uuidString + "_" + sourceName)
            // received.file is already a private system copy: move it so a large video
            // does not need twice its size; adopt() copies only if the move fails.
            try PhotoImportStorage.adopt(received.file, to: destinationURL)
            return ImportedPhotoVideo(url: destinationURL, displayName: sourceName)
        }
    }
}
