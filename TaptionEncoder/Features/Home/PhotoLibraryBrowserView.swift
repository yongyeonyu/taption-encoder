import Photos
import SwiftUI
import UIKit

private struct VideoAlbum: Identifiable, Sendable {
    let id: String
    let title: String
}

private enum PhotoVideoCatalog {
    static func albums() -> [VideoAlbum] {
        var albums = [VideoAlbum(id: "library", title: String(localized: "Videos"))]
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return albums }
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { album, _, _ in
            albums.append(VideoAlbum(id: album.localIdentifier, title: album.localizedTitle ?? "Album"))
        }
        return albums
    }

    static func videos(in albumID: String) -> [PhotoLibraryVideo] {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType = %d", PHAssetMediaType.video.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result: PHFetchResult<PHAsset>
        if albumID == "library" { result = PHAsset.fetchAssets(with: .video, options: options) }
        else if let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject {
            result = PHAsset.fetchAssets(in: album, options: options)
        } else { return [] }
        var videos: [PhotoLibraryVideo] = []
        result.enumerateObjects { asset, _, _ in
            if let resource = PhotoLibraryVideoResource.currentResource(for: asset) {
                videos.append(PhotoLibraryVideo(id: asset.localIdentifier, fileName: resource.originalFilename, duration: asset.duration))
            }
        }
        return videos
    }
}

struct PhotoLibraryBrowserView: View {
    var onSelect: (PhotoLibrarySelection) -> Void
    var onChooseOneVideo: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var albums: [VideoAlbum] = []
    @State private var albumID = "library"
    @State private var videos: [PhotoLibraryVideo] = []
    @State private var isLoading = true
    @State private var loadOperationID = UUID()
    @State private var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var isSelecting = false
    @State private var checkedIDs: Set<String> = []

    private var albumName: String { albums.first { $0.id == albumID }?.title ?? String(localized: "Videos") }

    /// Checked videos in album order, so the queue keeps the order the user sees.
    private var checkedVideos: [PhotoLibraryVideo] { videos.filter { checkedIDs.contains($0.id) } }

    private func tap(_ video: PhotoLibraryVideo) {
        if isSelecting {
            if checkedIDs.contains(video.id) { checkedIDs.remove(video.id) } else { checkedIDs.insert(video.id) }
        } else {
            onSelect(PhotoLibrarySelection(albumName: albumName, videos: videos, selectedID: video.id))
        }
    }

    private func addChecked() {
        let chosen = checkedVideos
        guard let first = chosen.first else { return }
        onSelect(PhotoLibrarySelection(albumName: albumName, videos: videos, selectedID: first.id,
                                       queuedIDs: chosen.map(\.id)))
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading { ProgressView("Loading videos…") }
                else if status == .authorized || status == .limited {
                    ScrollView {
                        // The Photos app's grid: three square tiles a row, edge to edge, hairline gaps,
                        // the length in the corner and no file names.
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                            ForEach(videos) { video in
                                Button {
                                    tap(video)
                                } label: {
                                    PhotoVideoTile(video: video, isSelecting: isSelecting,
                                                   isChecked: checkedIDs.contains(video.id))
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("album.video.\(video.id)")
                                .accessibilityLabel("\(video.fileName), \(MediaDisplayFormatting.time(video.duration))")
                                .accessibilityAddTraits(isSelecting && checkedIDs.contains(video.id) ? .isSelected : [])
                            }
                        }
                        if videos.isEmpty { ContentUnavailableView("No videos", systemImage: "video") }
                        if status == .limited {
                            Text("Showing videos you allowed in Photos.").font(.footnote).foregroundStyle(.secondary).padding()
                        }
                    }
                } else {
                    ContentUnavailableView {
                        Label("Album access", systemImage: "photo.on.rectangle")
                    } description: {
                        Text("Allow Photos access in Settings to browse an album, or choose one video.")
                    } actions: {
                        Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
                        Button("Choose one video", action: onChooseOneVideo)
                    }
                }
            }
            .navigationTitle("Album")
            .safeAreaInset(edge: .bottom) {
                if isSelecting {
                    Button {
                        addChecked()
                    } label: {
                        Text(checkedVideos.isEmpty ? String(localized: "Select videos") : (checkedVideos.count == 1 ? String(localized: "Add 1 video") : String(localized: "Add \(checkedVideos.count) videos")))
                            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(checkedVideos.isEmpty)
                    .padding(.horizontal).padding(.vertical, 8)
                    .background(.bar)
                    .accessibilityIdentifier("album.addSelected")
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.accessibilityIdentifier("album.close") }
                if status == .authorized || status == .limited, !videos.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(isSelecting ? String(localized: "Done") : String(localized: "Select")) {
                            isSelecting.toggle()
                            checkedIDs.removeAll()
                        }
                        .accessibilityIdentifier("album.selectToggle")
                    }
                }
                if !albums.isEmpty {
                    ToolbarItem(placement: .principal) {
                        Picker("Album", selection: $albumID) { ForEach(albums) { Text($0.title).tag($0.id) } }
                            .pickerStyle(.menu).accessibilityIdentifier("album.collection")
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .task(id: albumID) {
            checkedIDs.removeAll()
            await reload(requestAccess: true)
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await reload(requestAccess: false) } } }
    }

    @MainActor private func reload(requestAccess: Bool) async {
        let operationID = UUID()
        loadOperationID = operationID
        isLoading = true
        let access: PHAuthorizationStatus
        if requestAccess, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        } else { access = PHPhotoLibrary.authorizationStatus(for: .readWrite) }
        guard loadOperationID == operationID, !Task.isCancelled else { return }
        status = access
        guard status == .authorized || status == .limited else { videos = []; albums = []; isLoading = false; return }
        let id = albumID
        let result = await Task.detached(priority: .userInitiated) { (PhotoVideoCatalog.albums(), PhotoVideoCatalog.videos(in: id)) }.value
        guard !Task.isCancelled, albumID == id, loadOperationID == operationID,
              PHPhotoLibrary.authorizationStatus(for: .readWrite) == access else { return }
        albums = result.0
        videos = result.1
        isLoading = false
    }
}

private struct PhotoVideoTile: View {
    var video: PhotoLibraryVideo
    var isSelecting: Bool
    var isChecked: Bool

    var body: some View {
        // A square that takes the column's width; the thumbnail fills it and never sets the size itself.
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay { PhotoVideoThumbnail(assetID: video.id) }
            .background(TaptionTheme.elevatedSurface)
            .clipped()
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [.clear, .black.opacity(0.45)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 28)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomTrailing) {
                if isSelecting {
                    Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, isChecked ? Color.accentColor : Color.black.opacity(0.2))
                        .shadow(radius: 1)
                        .padding(5)
                } else {
                    Text(MediaDisplayFormatting.time(video.duration))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(radius: 1)
                        .padding(.trailing, 5).padding(.bottom, 4)
                }
            }
            .overlay {
                if isSelecting, isChecked { Color.white.opacity(0.2).allowsHitTesting(false) }
            }
            .contentShape(Rectangle())
    }
}

private struct PhotoVideoThumbnail: UIViewRepresentable {
    var assetID: String
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView(); view.contentMode = .scaleAspectFill; view.clipsToBounds = true
        // Without these the image's own size wins over the tile's and pushes the grid sideways.
        for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] {
            view.setContentHuggingPriority(.defaultLow, for: axis)
            view.setContentCompressionResistancePriority(.defaultLow, for: axis)
        }
        return view
    }
    func updateUIView(_ view: UIImageView, context: Context) {
        context.coordinator.load(assetID, into: view)
    }
    static func dismantleUIView(_ view: UIImageView, coordinator: Coordinator) { coordinator.cancel() }
    final class Coordinator {
        private var id: String?
        private var request: PHImageRequestID?
        func load(_ assetID: String, into view: UIImageView) {
            guard id != assetID else { return }
            cancel(); id = assetID; view.image = UIImage(systemName: "video")
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else { return }
            let options = PHImageRequestOptions(); options.isNetworkAccessAllowed = false; options.resizeMode = .fast
            request = PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 300, height: 300), contentMode: .aspectFill, options: options) { [weak self, weak view] image, _ in
                DispatchQueue.main.async { guard self?.id == assetID, let image else { return }; view?.image = image }
            }
        }
        func cancel() { if let request { PHImageManager.default().cancelImageRequest(request) }; request = nil; id = nil }
        deinit { cancel() }
    }
}
