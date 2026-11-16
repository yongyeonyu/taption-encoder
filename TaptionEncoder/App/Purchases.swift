import Foundation
import StoreKit

/// The three in-app purchases. Identifiers must match App Store Connect and `Products.storekit`.
enum StoreProduct: String, CaseIterable, Sendable {
    case stars20 = "com.taption.encoder.stars.20"
    case stars100 = "com.taption.encoder.stars.100"
    case lifetimeUnlock = "com.taption.encoder.unlock.lifetime"

    /// Stars a single purchase adds to the wallet. The lifetime unlock adds none: it removes the need.
    var baseStarCount: Int {
        switch self {
        case .stars20: return 20
        case .stars100: return 100
        case .lifetimeUnlock: return 0
        }
    }
}

enum PurchaseGrantPolicy {
    /// Extra Stars on the very first Star purchase, to lower the first-payment hurdle.
    static let firstPurchaseBonus = 10

    /// Only the 20-pack carries the bonus, so the 100-pack stays the better per-Star price.
    static func starsToGrant(for product: StoreProduct, totalPurchasedBefore: Int) -> Int {
        guard product.baseStarCount > 0 else { return 0 }
        let isFirstStarPurchase = totalPurchasedBefore <= 0
        let bonus = (product == .stars20 && isFirstStarPurchase) ? firstPurchaseBonus : 0
        return product.baseStarCount + bonus
    }
}

/// Whether the lifetime unlock is owned. Read synchronously by ad code and the encoding start path,
/// so it is a cached flag; StoreKit's current entitlements are the source of truth and overwrite it.
protocol LifetimeUnlockStoring: Sendable {
    var isUnlocked: Bool { get }
    func setUnlocked(_ unlocked: Bool)
}

struct UserDefaultsLifetimeUnlockStore: LifetimeUnlockStoring, @unchecked Sendable {
    static let shared = UserDefaultsLifetimeUnlockStore()
    static let key = "com.taption.encoder.lifetimeUnlock.cached"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isUnlocked: Bool {
        defaults.bool(forKey: Self.key)
    }

    func setUnlocked(_ unlocked: Bool) {
        defaults.set(unlocked, forKey: Self.key)
    }
}

/// The single place the app asks whether the lifetime unlock is owned.
/// Ads and the Star charge read it synchronously; tests swap `store`.
enum LifetimeUnlock {
    nonisolated(unsafe) static var store: LifetimeUnlockStoring = UserDefaultsLifetimeUnlockStore.shared

    static var isActive: Bool {
        store.isUnlocked
    }
}

extension Notification.Name {
    /// Posted after a transaction that arrived outside a purchase call (Ask to Buy, refund,
    /// another device) changed Stars or the lifetime unlock. The home screen refreshes on it.
    static let purchasesDidChange = Notification.Name("com.taption.encoder.purchasesDidChange")
}

struct StoreProductInfo: Identifiable, Equatable, Sendable {
    let product: StoreProduct
    let displayName: String
    let displayPrice: String

    var id: String { product.rawValue }
}

enum PurchaseOutcome: Equatable, Sendable {
    case starsGranted(Int)
    case lifetimeUnlocked
    case pending
    case cancelled
}

enum PurchaseError: LocalizedError, Equatable {
    case productUnavailable
    case unverified

    var errorDescription: String? {
        switch self {
        case .productUnavailable:
            return "This purchase is not available right now."
        case .unverified:
            return "The purchase could not be verified."
        }
    }
}

protocol PurchaseServing: Sendable {
    func loadProducts() async -> [StoreProductInfo]
    func purchase(_ product: StoreProduct) async throws -> PurchaseOutcome
    /// Re-reads the App Store's entitlements. Returns whether the lifetime unlock is owned.
    func restorePurchases() async throws -> Bool
    /// Starts listening for transactions that arrive outside a purchase call (Ask to Buy, refunds).
    func startObservingTransactions() async
}

/// Applies one verified transaction to local state. Split from StoreKit so it can be tested.
struct PurchaseFulfillment: Sendable {
    let walletStore: StarWalletManaging & Sendable
    let unlockStore: LifetimeUnlockStoring

    func fulfill(
        product: StoreProduct,
        transactionID: UInt64,
        isRevoked: Bool
    ) async throws -> PurchaseOutcome {
        if product == .lifetimeUnlock {
            unlockStore.setUnlocked(!isRevoked)
            return isRevoked ? .cancelled : .lifetimeUnlocked
        }
        // A refunded Star pack keeps its Stars: they may already be spent, and StoreKit
        // does not let the app take consumables back.
        guard !isRevoked else {
            return .starsGranted(0)
        }
        // The wallet checks and records the transaction in the same save, so a redelivery
        // after a crash, or two deliveries at once, credit it only once.
        let count = try await walletStore.creditPurchase(product: product, transactionID: transactionID)
        return .starsGranted(count)
    }
}

actor StoreKitPurchaseService: PurchaseServing {
    private let fulfillment: PurchaseFulfillment
    private var productsByID: [String: Product] = [:]
    private var updatesTask: Task<Void, Never>?
    /// Bumped whenever a lifetime transaction is handled, so a launch scan that started earlier
    /// can't overwrite a purchase that finished while it ran.
    private var lifetimeChangeCount = 0

    init(fulfillment: PurchaseFulfillment) {
        self.fulfillment = fulfillment
    }

    func loadProducts() async -> [StoreProductInfo] {
        do {
            let products = try await Product.products(for: StoreProduct.allCases.map(\.rawValue))
            productsByID = Dictionary(uniqueKeysWithValues: products.map { ($0.id, $0) })
        } catch {
            AppLogger.error(
                "Store products failed to load",
                category: .app,
                metadata: ["error": error.localizedDescription]
            )
        }
        return StoreProduct.allCases.compactMap { item in
            guard let product = productsByID[item.rawValue] else { return nil }
            return StoreProductInfo(
                product: item,
                displayName: product.displayName,
                displayPrice: product.displayPrice
            )
        }
    }

    func purchase(_ product: StoreProduct) async throws -> PurchaseOutcome {
        if productsByID[product.rawValue] == nil {
            _ = await loadProducts()
        }
        guard let storeProduct = productsByID[product.rawValue] else {
            throw PurchaseError.productUnavailable
        }
        switch try await storeProduct.purchase() {
        case .success(let verification):
            return try await handle(verification)
        case .pending:
            return .pending
        case .userCancelled:
            return .cancelled
        @unknown default:
            return .cancelled
        }
    }

    func restorePurchases() async throws -> Bool {
        try await AppStore.sync()
        return await refreshLifetimeEntitlement()
    }

    func startObservingTransactions() async {
        guard updatesTask == nil else { return }
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                await self?.handleUpdate(update)
            }
        }
        _ = await refreshLifetimeEntitlement()
    }

    private func handleUpdate(_ update: VerificationResult<Transaction>) async {
        do {
            _ = try await handle(update)
            await MainActor.run {
                NotificationCenter.default.post(name: .purchasesDidChange, object: nil)
            }
        } catch {
            AppLogger.error(
                "Store transaction update could not be applied",
                category: .app,
                metadata: ["error": error.localizedDescription]
            )
        }
    }

    /// The cached flag follows the App Store: a refund or a sign-out clears it on the next launch.
    private func refreshLifetimeEntitlement() async -> Bool {
        let changeCountAtStart = lifetimeChangeCount
        var owned = false
        for await entitlement in Transaction.currentEntitlements {
            if case .verified(let transaction) = entitlement,
               transaction.productID == StoreProduct.lifetimeUnlock.rawValue,
               transaction.revocationDate == nil {
                owned = true
            }
        }
        if owned || lifetimeChangeCount == changeCountAtStart {
            fulfillment.unlockStore.setUnlocked(owned)
        }
        return fulfillment.unlockStore.isUnlocked
    }

    private func handle(_ verification: VerificationResult<Transaction>) async throws -> PurchaseOutcome {
        guard case .verified(let transaction) = verification else {
            throw PurchaseError.unverified
        }
        guard let product = StoreProduct(rawValue: transaction.productID) else {
            await transaction.finish()
            return .cancelled
        }
        if product == .lifetimeUnlock {
            lifetimeChangeCount += 1
        }
        // Finish only after the grant is persisted; an unfinished transaction is redelivered.
        let outcome = try await fulfillment.fulfill(
            product: product,
            transactionID: transaction.id,
            isRevoked: transaction.revocationDate != nil
        )
        await transaction.finish()
        return outcome
    }
}

actor FakePurchaseService: PurchaseServing {
    private let fulfillment: PurchaseFulfillment
    private var nextTransactionID: UInt64 = 1

    init(fulfillment: PurchaseFulfillment) {
        self.fulfillment = fulfillment
    }

    func loadProducts() async -> [StoreProductInfo] {
        StoreProduct.allCases.map {
            StoreProductInfo(product: $0, displayName: $0.rawValue, displayPrice: "$0.00")
        }
    }

    func purchase(_ product: StoreProduct) async throws -> PurchaseOutcome {
        defer { nextTransactionID += 1 }
        return try await fulfillment.fulfill(
            product: product,
            transactionID: nextTransactionID,
            isRevoked: false
        )
    }

    func restorePurchases() async throws -> Bool {
        fulfillment.unlockStore.isUnlocked
    }

    func startObservingTransactions() async {}
}
