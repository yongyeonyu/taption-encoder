import SwiftUI

/// Drives the store sheet. Shows only products the App Store actually returned,
/// so a missing or unapproved product never appears as a dead button.
@MainActor
final class StoreViewModel: ObservableObject {
    @Published private(set) var products: [StoreProductInfo] = []
    /// Starts true so the "unavailable" text doesn't flash before the first load begins.
    @Published private(set) var isLoading = true
    @Published private(set) var busyProduct: StoreProduct?
    @Published private(set) var isRestoring = false
    @Published private(set) var message: String?
    @Published private(set) var isUnlocked: Bool

    /// Whether the first-purchase bonus is still available. Only then is it advertised.
    let isFirstStarPurchase: Bool

    private let service: PurchaseServing?
    private let onWalletChanged: () -> Void

    init(
        service: PurchaseServing?,
        isFirstStarPurchase: Bool = true,
        onWalletChanged: @escaping () -> Void = {}
    ) {
        self.service = service
        self.isFirstStarPurchase = isFirstStarPurchase
        self.onWalletChanged = onWalletChanged
        self.isUnlocked = LifetimeUnlock.isActive
    }

    /// Pro owners have unlimited Stars, so Star packs would buy nothing.
    var visibleProducts: [StoreProductInfo] {
        isUnlocked ? [] : products
    }

    var isStoreUnavailable: Bool {
        !isLoading && products.isEmpty
    }

    func load() async {
        guard let service else {
            isLoading = false
            return
        }
        isLoading = true
        products = await service.loadProducts()
        isLoading = false
    }

    func buy(_ product: StoreProduct) async {
        guard let service, busyProduct == nil else { return }
        busyProduct = product
        defer { busyProduct = nil }
        do {
            switch try await service.purchase(product) {
            case .starsGranted(let count):
                message = count > 0 ? "\(count) Stars added." : nil
            case .lifetimeUnlocked:
                message = "Pro unlocked. Ads are off and Stars are unlimited."
            case .pending:
                message = "Purchase is waiting for approval."
            case .cancelled:
                message = nil
            }
        } catch {
            message = error.localizedDescription
        }
        isUnlocked = LifetimeUnlock.isActive
        onWalletChanged()
    }

    func restore() async {
        guard let service, !isRestoring else { return }
        isRestoring = true
        defer { isRestoring = false }
        do {
            let owned = try await service.restorePurchases()
            message = owned ? "Pro restored." : "No previous Pro purchase was found."
        } catch {
            message = error.localizedDescription
        }
        isUnlocked = LifetimeUnlock.isActive
        onWalletChanged()
    }
}

struct StoreSheetView: View {
    @StateObject private var model: StoreViewModel

    init(
        service: PurchaseServing?,
        isFirstStarPurchase: Bool = true,
        onWalletChanged: @escaping () -> Void = {}
    ) {
        _model = StateObject(wrappedValue: StoreViewModel(
            service: service,
            isFirstStarPurchase: isFirstStarPurchase,
            onWalletChanged: onWalletChanged
        ))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if model.isUnlocked {
                    Label("Pro is active. Ads are off and Stars are unlimited.", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(TaptionTheme.accent)
                        .accessibilityIdentifier("store.proActive")
                }
                if model.isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                } else if model.isStoreUnavailable {
                    Text("The store is unavailable right now.")
                        .foregroundStyle(TaptionTheme.mutedText)
                        .accessibilityIdentifier("store.unavailable")
                    Button("Try Again") {
                        Task { await model.load() }
                    }
                    .accessibilityIdentifier("store.retry")
                }
                ForEach(model.visibleProducts) { info in
                    productRow(info)
                }
                if let message = model.message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(TaptionTheme.primaryText)
                }
                Button {
                    Task { await model.restore() }
                } label: {
                    Text(model.isRestoring ? "Restoring..." : "Restore Purchases")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.isRestoring)
                .accessibilityIdentifier("store.restore")
                Text("Stars are used to convert videos. Watching an ad still earns a free Star.")
                    .font(.footnote)
                    .foregroundStyle(TaptionTheme.mutedText)
            }
            .padding(20)
        }
        .task { await model.load() }
    }

    private func productRow(_ info: StoreProductInfo) -> some View {
        Button {
            Task { await model.buy(info.product) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title(for: info.product))
                        .font(.headline)
                        .foregroundStyle(TaptionTheme.primaryText)
                    Text(detail(for: info.product))
                        .font(.footnote)
                        .foregroundStyle(TaptionTheme.mutedText)
                }
                Spacer()
                if model.busyProduct == info.product {
                    ProgressView()
                } else {
                    Text(info.displayPrice)
                        .font(.headline)
                        .foregroundStyle(TaptionTheme.accent)
                }
            }
            .padding(16)
            .background(TaptionTheme.surface, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(model.busyProduct != nil)
        .accessibilityIdentifier("store.product.\(info.product.rawValue)")
    }

    private func title(for product: StoreProduct) -> String {
        switch product {
        case .lifetimeUnlock: return "Pro Lifetime"
        case .stars20: return "20 Stars"
        case .stars100: return "100 Stars"
        }
    }

    private func detail(for product: StoreProduct) -> String {
        switch product {
        case .lifetimeUnlock: return "No ads, unlimited Stars, one payment"
        case .stars20: return model.isFirstStarPurchase ? "+10 bonus Stars if this is your first Star purchase" : "For video conversion"
        case .stars100: return "Best value per Star"
        }
    }
}
