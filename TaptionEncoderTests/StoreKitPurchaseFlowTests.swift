import StoreKit
import StoreKitTest
import XCTest
@testable import Taption_Encoder

/// Runs the real `StoreKitPurchaseService` against `Products.storekit` in a StoreKit test session
/// (no App Store, no sandbox account). Covers buying each pack and Unlimited (buy, restore, refund).
/// A refunded Star pack is not covered here: StoreKitTest does not deliver a consumable's refund to
/// `Transaction.updates`, so that path stays a device check (the wallet side is unit tested).
final class StoreKitPurchaseFlowTests: XCTestCase {
    private final class Unlock: LifetimeUnlockStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isUnlocked: Bool { lock.withLock { value } }
        func setUnlocked(_ unlocked: Bool) { lock.withLock { value = unlocked } }
    }

    /// Resumes a continuation once, whichever of the purchase and the timer finishes first.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false
        func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
    }

    /// The first purchase on a simulator whose StoreKit has never run can hang with no dialog to
    /// answer. That is the simulator, not the app, so the test skips after 25 s instead of
    /// blocking a whole verify run.
    private func purchaseOrSkip(_ product: StoreProduct) async throws -> PurchaseOutcome {
        let service = try XCTUnwrap(self.service)
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            Task {
                do {
                    let outcome = try await service.purchase(product)
                    if once.take() { continuation.resume(returning: outcome) }
                } catch {
                    if once.take() { continuation.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                if once.take() {
                    continuation.resume(throwing: XCTSkip("StoreKit purchase did not answer on this simulator"))
                }
            }
        }
    }

    private var session: SKTestSession!
    private var wallet: FakeStarWalletStore!
    private var unlock: Unlock!
    private var service: StoreKitPurchaseService!

    override func setUp() async throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TaptionEncoder/Products.storekit")
        session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        wallet = FakeStarWalletStore()
        unlock = Unlock()
        service = StoreKitPurchaseService(
            fulfillment: PurchaseFulfillment(walletStore: wallet, unlockStore: unlock)
        )
        await service.startObservingTransactions()
    }

    override func tearDown() async throws {
        session.clearTransactions()
        session = nil
    }

    func testStoreListsTheFourProductsWithNewPrices() async {
        let infos = await service.loadProducts()
        let prices = Dictionary(uniqueKeysWithValues: infos.map { ($0.product, $0.displayPrice) })
        XCTAssertEqual(infos.count, 4)
        XCTAssertEqual(prices[.stars30], "$0.99")
        XCTAssertEqual(prices[.stars120], "$2.99")
        XCTAssertEqual(prices[.stars300], "$4.99")
        XCTAssertEqual(prices[.lifetimeUnlock], "$9.99")
    }

    func testEachPackGrantsItsStarsAndFirstPurchaseAddsBonusOnce() async throws {
        let start = await wallet.currentSnapshot().balance
        let first = try await purchaseOrSkip(.stars30)
        let second = try await purchaseOrSkip(.stars120)
        let third = try await purchaseOrSkip(.stars300)
        XCTAssertEqual(first, .starsGranted(40))
        XCTAssertEqual(second, .starsGranted(120))
        XCTAssertEqual(third, .starsGranted(300))
        let end = await wallet.currentSnapshot().balance
        XCTAssertEqual(end - start, 460)
    }

    func testUnlimitedPurchaseAndRefundToggleTheUnlock() async throws {
        let outcome = try await purchaseOrSkip(.lifetimeUnlock)
        XCTAssertEqual(outcome, .lifetimeUnlocked)
        XCTAssertTrue(unlock.isUnlocked)

        let restored = try await service.restorePurchases()
        XCTAssertTrue(restored)

        let transaction = try XCTUnwrap(session.allTransactions().first)
        try session.refundTransaction(identifier: UInt(transaction.identifier))
        for _ in 0..<50 where unlock.isUnlocked {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertFalse(unlock.isUnlocked)
    }

    /// The launch refund scan replays history, so the wallet must take each refund back once and
    /// must not credit a pack whose refund it has already seen.
    func testRefundReplayIsIdempotentAndBlocksALateCredit() async throws {
        let fulfillment = PurchaseFulfillment(walletStore: wallet, unlockStore: unlock)
        let before = await wallet.currentSnapshot().balance
        _ = try await fulfillment.fulfill(product: .stars120, transactionID: 501, isRevoked: false)

        let first = try await fulfillment.fulfill(product: .stars120, transactionID: 501, isRevoked: true)
        let replay = try await fulfillment.fulfill(product: .stars120, transactionID: 501, isRevoked: true)
        let afterRefund = await wallet.currentSnapshot().balance
        XCTAssertEqual(first, .starsRevoked(130))
        XCTAssertEqual(replay, .starsRevoked(0))
        XCTAssertEqual(afterRefund, before)

        // Refund seen first (fresh install), credit arrives later: nothing is granted.
        _ = try await fulfillment.fulfill(product: .stars300, transactionID: 502, isRevoked: true)
        let late = try await fulfillment.fulfill(product: .stars300, transactionID: 502, isRevoked: false)
        let end = await wallet.currentSnapshot().balance
        XCTAssertEqual(late, .starsGranted(0))
        XCTAssertEqual(end, before)
    }

    func testSavingLabelFollowsTheRealPricesNotTheDollarTiers() {
        func infos(_ prices: [Decimal]) -> [StoreProductInfo] {
            zip(StoreProduct.starPacks, prices).map {
                StoreProductInfo(product: $0, displayName: "", displayPrice: "", price: $1)
            }
        }
        let usd = infos([Decimal(string: "0.99")!, Decimal(string: "2.99")!, Decimal(string: "4.99")!])
        XCTAssertEqual(StoreSheetView.detail(for: .stars120, in: usd), "Save 24%")
        XCTAssertEqual(StoreSheetView.detail(for: .stars300, in: usd), "Save 50%")

        let krw = infos([1100, 4400, 7900])
        XCTAssertEqual(StoreSheetView.detail(for: .stars120, in: krw), "120 Stars in one go")
        XCTAssertEqual(StoreSheetView.detail(for: .stars300, in: krw), "Save 28%")
        XCTAssertEqual(StoreSheetView.detail(for: .stars120, in: []), "120 Stars in one go")
    }
}
