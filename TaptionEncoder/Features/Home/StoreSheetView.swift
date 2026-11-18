import StoreKit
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
    @Published private(set) var refundablePurchases: [RefundablePurchase] = []
    @Published private(set) var isLoadingRefunds = false

    /// Whether the first-purchase bonus is still available. Only then is it advertised. It turns
    /// off as soon as a pack is bought, so an open sheet stops promising a bonus already paid out.
    @Published private(set) var isFirstStarPurchase: Bool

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

    /// Unlimited first, then Star packs from small to large. Unlimited owners see no packs.
    var visibleProducts: [StoreProductInfo] {
        guard !isUnlocked else { return [] }
        return products.sorted { lhs, rhs in
            Self.displayOrder(lhs.product) < Self.displayOrder(rhs.product)
        }
    }

    var isStoreUnavailable: Bool {
        !isLoading && products.isEmpty
    }

    /// Product ids without the bundle prefix, e.g. `stars.30`.
    static func analyticsTag(_ product: StoreProduct) -> String {
        product.rawValue.replacingOccurrences(of: "com.taption.encoder.", with: "")
    }

    static func displayOrder(_ product: StoreProduct) -> Int {
        product == .lifetimeUnlock ? -1 : product.baseStarCount
    }

    func load() async {
        guard let service else {
            isLoading = false
            return
        }
        isLoading = true
        products = await service.loadProducts()
        isLoading = false
        ProductAnalytics.purchaseEvent("store_opened", attributes: [
            "products_loaded": products.count,
            "unlimited_cached": LifetimeUnlock.isActive
        ])
    }

    func buy(_ product: StoreProduct) async {
        guard let service, busyProduct == nil else { return }
        busyProduct = product
        defer { busyProduct = nil }
        let productTag = Self.analyticsTag(product)
        ProductAnalytics.purchaseEvent("started", attributes: ["product": productTag])
        var outcomeTag = "failed"
        defer {
            ProductAnalytics.purchaseEvent("finished", attributes: [
                "product": productTag,
                "outcome": outcomeTag,
                "unlimited_cached": LifetimeUnlock.isActive
            ])
        }
        do {
            let outcome = try await service.purchase(product)
            switch outcome {
            case .starsGranted: outcomeTag = "stars_granted"
            case .starsRevoked: outcomeTag = "stars_revoked"
            case .lifetimeUnlocked: outcomeTag = "unlimited_unlocked"
            case .pending: outcomeTag = "pending"
            case .cancelled: outcomeTag = "cancelled"
            }
            switch outcome {
            case .starsGranted(let count):
                message = count > 0 ? "\(count) Stars added." : nil
                if count > 0 { isFirstStarPurchase = false }
            case .starsRevoked:
                message = nil
            case .lifetimeUnlocked:
                message = "Unlimited is active. Ads are off and Stars are unlimited."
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
            ProductAnalytics.purchaseEvent("restore_finished", attributes: ["unlimited_owned": owned])
            message = owned ? "Unlimited restored." : "No previous Unlimited purchase was found."
        } catch {
            message = error.localizedDescription
        }
        isUnlocked = LifetimeUnlock.isActive
        onWalletChanged()
    }

    func loadRefundablePurchases() async {
        guard let service else { return }
        isLoadingRefunds = true
        refundablePurchases = await service.refundablePurchases()
        isLoadingRefunds = false
    }

    /// Apple decides the refund; the wallet change arrives later as a revoked transaction.
    func refundRequestFinished(_ result: Result<StoreKit.Transaction.RefundRequestStatus, StoreKit.Transaction.RefundRequestError>) {
        switch result {
        case .success(.success):
            message = "Refund requested. Apple will email you the result."
        case .success:
            message = nil
        case .failure(let error):
            message = error.localizedDescription
        }
        onWalletChanged()
    }
}

/// The store, used three ways: the menu's Store, the daily launch promotion and the Star badge.
struct StoreSheetView: View {
    @StateObject private var model: StoreViewModel
    private let showsPromotionHeader: Bool
    private let onWatchAd: (() -> Void)?
    @State private var isRefundListPresented = false

    init(
        service: PurchaseServing?,
        isFirstStarPurchase: Bool = true,
        showsPromotionHeader: Bool = false,
        onWatchAd: (() -> Void)? = nil,
        onWalletChanged: @escaping () -> Void = {}
    ) {
        _model = StateObject(wrappedValue: StoreViewModel(
            service: service,
            isFirstStarPurchase: isFirstStarPurchase,
            onWalletChanged: onWalletChanged
        ))
        self.showsPromotionHeader = showsPromotionHeader
        self.onWatchAd = onWatchAd
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if showsPromotionHeader {
                    promotionHeader
                }
                if model.isUnlocked {
                    Label("Unlimited is active. Ads are off and Stars are unlimited.", systemImage: "checkmark.seal.fill")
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
                if !model.isUnlocked, model.isFirstStarPurchase, !model.visibleProducts.isEmpty {
                    Label("First Star purchase: +10 bonus Stars on any pack", systemImage: "gift.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(TaptionTheme.reward)
                        .accessibilityIdentifier("store.firstPurchaseBonus")
                }
                ForEach(model.visibleProducts) { info in
                    productRow(info)
                }
                if let message = model.message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(TaptionTheme.primaryText)
                }
                if let onWatchAd, !model.isUnlocked {
                    Button(action: onWatchAd) {
                        Label("Watch Ad for 1 Star", systemImage: "play.rectangle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("store.watchAd")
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
                policyFooter
            }
            .padding(20)
        }
        .task { await model.load() }
        // Apple's payment and refund sheets must not come back to an app-open ad.
        .onAppear { AdMobBootstrapper.beginStoreAppOpenAdSuppression() }
        .onDisappear { AdMobBootstrapper.endStoreAppOpenAdSuppression() }
        .sheet(isPresented: $isRefundListPresented) {
            RefundRequestListView(model: model)
        }
    }

    private var promotionHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Get Stars", systemImage: "star.fill")
                .font(.title2.weight(.bold))
                .foregroundStyle(TaptionTheme.reward)
            Text("One Star converts one video. Go Unlimited to remove ads and never count Stars again.")
                .font(.subheadline)
                .foregroundStyle(TaptionTheme.mutedText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("store.promotion")
    }

    private var policyFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Restore Purchases brings back Unlimited on this Apple ID. Star packs are used up as you convert and are not restored.")
            Text("Refunds are decided by Apple. When a Star pack is refunded, only its unused Stars are removed; Stars you already used stay used. Refunding Unlimited turns ads back on.")
            Button("Request a Refund") {
                isRefundListPresented = true
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(TaptionTheme.accent)
            .accessibilityIdentifier("store.requestRefund")
        }
        .font(.footnote)
        .foregroundStyle(TaptionTheme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func productRow(_ info: StoreProductInfo) -> some View {
        let isUnlimited = info.product == .lifetimeUnlock
        return Button {
            Task { await model.buy(info.product) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.title(for: info.product))
                        .font(.headline)
                        .foregroundStyle(TaptionTheme.primaryText)
                    Text(Self.detail(for: info.product))
                        .font(.footnote)
                        .foregroundStyle(isUnlimited ? TaptionTheme.reward : TaptionTheme.mutedText)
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
            .overlay {
                if isUnlimited {
                    RoundedRectangle(cornerRadius: 14).stroke(TaptionTheme.reward, lineWidth: 1.5)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(model.busyProduct != nil)
        .accessibilityIdentifier("store.product.\(info.product.rawValue)")
    }

    static func title(for product: StoreProduct) -> String {
        switch product {
        case .lifetimeUnlock: return "Unlimited"
        default: return "\(product.baseStarCount) Stars"
        }
    }

    /// Savings are against the 30-pack's per-Star price ($0.99 / 30): 120 for $2.99 is 25% less, 300 for $4.99 is 50% less.
    static func detail(for product: StoreProduct) -> String {
        switch product {
        case .lifetimeUnlock: return "Best value: no ads, unlimited Stars, one payment"
        case .stars30: return "Try it out"
        case .stars120: return "Save 25%"
        case .stars300: return "Save 50%"
        }
    }
}

/// Lists purchases Apple can still refund and opens Apple's own refund request sheet for one.
private struct RefundRequestListView: View {
    @ObservedObject var model: StoreViewModel
    @State private var selectedTransactionID: UInt64?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.isLoadingRefunds {
                    ProgressView()
                } else if model.refundablePurchases.isEmpty {
                    Text("No purchases to refund were found for this Apple ID.")
                        .foregroundStyle(TaptionTheme.mutedText)
                }
                ForEach(model.refundablePurchases) { purchase in
                    Button {
                        selectedTransactionID = purchase.transactionID
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(StoreSheetView.title(for: purchase.product))
                            Text(purchase.purchaseDate.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(TaptionTheme.mutedText)
                        }
                    }
                    .accessibilityIdentifier("store.refund.\(purchase.transactionID)")
                }
                Section {
                    Text("Only unused Stars from a refunded pack are removed.")
                        .font(.footnote)
                        .foregroundStyle(TaptionTheme.mutedText)
                }
            }
            .navigationTitle("Request a Refund")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await model.loadRefundablePurchases() }
            .refundRequestSheet(
                for: selectedTransactionID ?? 0,
                isPresented: Binding(
                    get: { selectedTransactionID != nil },
                    set: { if !$0 { selectedTransactionID = nil } }
                )
            ) { result in
                model.refundRequestFinished(result)
                Task { await model.loadRefundablePurchases() }
            }
        }
    }
}

/// The launch promotion shows at most once per calendar day, never to Unlimited owners,
/// and never when the store can't sell anything.
struct StarPromotionSchedule {
    static let lastShownKey = "store.starPromotion.lastShownAt"

    var defaults: UserDefaults = .standard
    var calendar: Calendar = .current

    func shouldShow(now: Date = Date(), isUnlimited: Bool, hasStore: Bool) -> Bool {
        guard hasStore, !isUnlimited else { return false }
        guard let lastShown = defaults.object(forKey: Self.lastShownKey) as? Date else { return true }
        return !calendar.isDate(lastShown, inSameDayAs: now)
    }

    func markShown(now: Date = Date()) {
        defaults.set(now, forKey: Self.lastShownKey)
    }
}
