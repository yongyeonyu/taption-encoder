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
    }

    func buy(_ product: StoreProduct) async {
        guard let service, busyProduct == nil else { return }
        busyProduct = product
        defer { busyProduct = nil }
        let packTier = product.analyticsPackTier
        ProductAnalytics.purchaseEvent("started", attributes: ["pack_tier": packTier])
        var outcomeTag = "failed"
        defer {
            ProductAnalytics.purchaseEvent("finished", attributes: [
                "pack_tier": packTier,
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
                message = String(localized: "Unlimited is active. Ads are off and Stars are unlimited.")
            case .pending:
                message = String(localized: "Purchase is waiting for approval.")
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
            ProductAnalytics.featureUsed("store", "restore")
            message = owned ? String(localized: "Unlimited restored.") : String(localized: "No previous Unlimited purchase was found.")
        } catch {
            message = error.localizedDescription
        }
        isUnlocked = LifetimeUnlock.isActive
        onWalletChanged()
    }
}

/// The store, used three ways: the menu's Store, the daily launch promotion and the Star badge.
struct StoreSheetView: View {
    @StateObject private var model: StoreViewModel
    private let showsPromotionHeader: Bool
    private let onWatchAd: (() -> Void)?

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
        screenBody.analyticsScreen(.store, returnsTo: .home)
    }

    @ViewBuilder
    private var screenBody: some View {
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
                    Text(model.isRestoring ? String(localized: "Restoring...") : String(localized: "Restore Purchases"))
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
        // Apple's payment sheet must not come back to an app-open ad.
        .onAppear {
            AdMobBootstrapper.beginStoreAppOpenAdSuppression()
            ProductAnalytics.featureUsed("store", "open")
        }
        .onDisappear { AdMobBootstrapper.endStoreAppOpenAdSuppression() }
    }

    private var promotionHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Get Stars", systemImage: "star.fill")
                .font(TaptionType.screenTitle)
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
            Text("Stars are kept on this device and do not move to another device.")
                .accessibilityIdentifier("store.starsStayOnDevice")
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
                    Text(Self.detail(for: info.product, in: model.products))
                        .font(.footnote)
                        .foregroundStyle(isUnlimited ? TaptionTheme.reward : TaptionTheme.mutedText)
                }
                Spacer()
                if model.busyProduct == info.product {
                    ProgressView()
                } else {
                    Text(info.displayPrice)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(TaptionTheme.accent)
                }
            }
            .padding(16)
            .background(TaptionTheme.surface, in: RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous))
            .overlay {
                // Every pack is tappable, so every pack draws the accessible edge; Unlimited keeps
                // its reward edge to stand out (docs/design-system.md §3.4).
                RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous)
                    .stroke(isUnlimited ? TaptionTheme.reward : TaptionTheme.focusBorder, lineWidth: isUnlimited ? 1.5 : 1)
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

    /// The saving is worked out from the storefront's real prices, against the 30-pack's price per
    /// Star, because other currencies do not scale like the dollar tiers (1,100 / 4,400 won is no
    /// saving at all). Nothing is claimed unless it rounds to at least 5%.
    static func detail(for product: StoreProduct, in products: [StoreProductInfo]) -> String {
        switch product {
        case .lifetimeUnlock: return String(localized: "Best value: no ads, unlimited Stars, one payment")
        case .stars30: return String(localized: "Try it out")
        case .stars120, .stars300:
            if let percent = savingPercent(for: product, in: products), percent >= 5 {
                return String(localized: "Save \(percent)%")
            }
            return String(localized: "\(product.baseStarCount) Stars in one go")
        }
    }

    static func savingPercent(for product: StoreProduct, in products: [StoreProductInfo]) -> Int? {
        guard let base = products.first(where: { $0.product == .stars30 }),
              let pack = products.first(where: { $0.product == product }),
              base.price > 0, pack.price > 0, product.baseStarCount > 0 else { return nil }
        let basePerStar = NSDecimalNumber(decimal: base.price).doubleValue / Double(StoreProduct.stars30.baseStarCount)
        let packPerStar = NSDecimalNumber(decimal: pack.price).doubleValue / Double(product.baseStarCount)
        return Int(((1 - packPerStar / basePerStar) * 100).rounded())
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
