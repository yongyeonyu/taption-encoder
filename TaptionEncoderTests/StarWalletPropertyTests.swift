import XCTest
@testable import Taption_Encoder

/// Properties of the Stars wallet over random histories: purchases, spending, failure refunds, ad rewards,
/// App Store refunds, relaunches and storage that fails.
final class StarWalletPropertyTests: XCTestCase {
    private enum Operation: CustomStringConvertible {
        case credit(StoreProduct, UInt64)
        case revoke(UInt64)
        case consume
        case refund
        case earn
        case relaunch

        var description: String {
            switch self {
            case .credit(let product, let id): return "credit(\(product.baseStarCount), \(id))"
            case .revoke(let id): return "revoke(\(id))"
            case .consume: return "consume"
            case .refund: return "refund"
            case .earn: return "earn"
            case .relaunch: return "relaunch"
            }
        }
    }

    private static func randomOperation(_ random: inout PropertyRandom) -> Operation {
        switch random.int(0...5) {
        case 0: return .credit(random.element(of: StoreProduct.starPacks), UInt64(random.int(1...6)))
        case 1: return .revoke(UInt64(random.int(1...6)))
        case 2: return .consume
        case 3: return .refund
        case 4: return .earn
        default: return .relaunch
        }
    }

    /// What every reachable wallet must satisfy.
    private static func brokenInvariant(_ wallet: StarWalletSnapshot) -> String? {
        if wallet.balance < 0 { return "negative balance \(wallet.balance)" }
        if wallet.purchaseGrants.values.contains(where: { $0 <= 0 }) { return "empty grant kept" }
        let unused = wallet.purchaseGrants.values.reduce(0, +)
        if unused > wallet.balance { return "unused purchased Stars \(unused) exceed balance \(wallet.balance)" }
        if Set(wallet.creditedTransactionIDs).count != wallet.creditedTransactionIDs.count {
            return "a transaction was credited twice"
        }
        if wallet.balance > wallet.totalPurchased + wallet.totalEarned { return "Stars out of nowhere" }
        return nil
    }

    /// A second description of the wallet, written without the app's arithmetic.
    private struct Model {
        var balance = StarWalletStore.initialInstallBonusStarCount
        var credited = Set<UInt64>()
        var revoked = Set<UInt64>()
        var grants: [UInt64: Int] = [:]
        var boughtBefore = false
        /// The pack each spent Star came from, nil for a Star that was not bought.
        var spent: [UInt64?] = []
    }

    func testRandomHistoriesMatchAnIndependentModelAcrossRelaunches() async throws {
        for run in 0..<150 {
            var random = PropertyRandom(seed: 0xA11E_0000 + UInt64(run))
            let harness = Harness()
            defer { harness.remove() }
            var store = harness.makeStore()
            _ = await store.currentSnapshot()
            var model = Model()
            var history: [Operation] = []

            for _ in 0..<random.int(1...30) {
                let operation = Self.randomOperation(&random)
                history.append(operation)
                switch operation {
                case .credit(let product, let id):
                    let added = try await store.creditPurchase(product: product, transactionID: id)
                    var expected = 0
                    if !model.credited.contains(id), !model.revoked.contains(id) {
                        expected = product.baseStarCount + (model.boughtBefore ? 0 : PurchaseGrantPolicy.firstPurchaseBonus)
                        model.credited.insert(id)
                        model.boughtBefore = true
                        model.grants[id] = expected
                        model.balance += expected
                    }
                    XCTAssertEqual(added, expected, "seed \(run): \(history)")
                case .revoke(let id):
                    let removed = try await store.revokePurchase(transactionID: id)
                    var expected = 0
                    if !model.revoked.contains(id) {
                        model.revoked.insert(id)
                        expected = min(model.grants.removeValue(forKey: id) ?? 0, model.balance)
                        model.balance -= expected
                    }
                    XCTAssertEqual(removed, expected, "seed \(run): \(history)")
                case .consume:
                    do {
                        _ = try await store.consumeStar(source: "property")
                        XCTAssertGreaterThan(model.balance, 0, "spent from an empty wallet, seed \(run): \(history)")
                        model.balance -= 1
                        model.spent.append(model.grants.keys.min())
                        if let oldest = model.grants.keys.min() {
                            model.grants[oldest]! -= 1
                            if model.grants[oldest] == 0 { model.grants[oldest] = nil }
                        }
                    } catch is StarWalletError {
                        XCTAssertEqual(model.balance, 0, "refused although Stars remain, seed \(run): \(history)")
                    }
                case .refund:
                    _ = try await store.refundStar(source: "property")
                    model.balance += 1
                    if let pack = model.spent.popLast() ?? nil, !model.revoked.contains(pack) {
                        model.grants[pack, default: 0] += 1
                    }
                case .earn:
                    _ = try await store.earnStar(source: "property")
                    model.balance += 1
                case .relaunch:
                    store = harness.makeStore()
                }
                let wallet = await store.currentSnapshot()
                if let broken = Self.brokenInvariant(wallet) {
                    return XCTFail("\(broken), seed \(run): \(history)")
                }
                guard wallet.balance == model.balance else {
                    return XCTFail("balance \(wallet.balance), model \(model.balance), seed \(run): \(history)")
                }
            }
        }
    }

    /// A change the store reports as failed must not be applied, and one it reports as done must stay, whichever
    /// protected write fails and whether or not the app is relaunched afterwards.
    func testAFailedWriteNeitherLosesNorAppliesAChange() async throws {
        for run in 0..<300 {
            var random = PropertyRandom(seed: 0xFA17_0000 + UInt64(run))
            let harness = Harness()
            defer { harness.remove() }
            var store = harness.makeStore()
            var balance = await store.currentSnapshot().balance
            var history: [String] = []

            for _ in 0..<random.int(1...12) {
                let operation = Self.randomOperation(&random)
                let failingWrite = random.int(0...2) == 0 ? random.element(of: FaultySecureStore.Write.allCases) : nil
                harness.secureStore.failingWrite = failingWrite
                history.append("\(operation)\(failingWrite.map { " with \($0) failing" } ?? "")")
                let before = balance
                do {
                    switch operation {
                    case .credit(let product, let id):
                        balance += try await store.creditPurchase(product: product, transactionID: id)
                    case .revoke(let id):
                        balance -= try await store.revokePurchase(transactionID: id)
                    case .consume:
                        _ = try await store.consumeStar(source: "property")
                        balance -= 1
                    case .refund:
                        _ = try await store.refundStar(source: "property")
                        balance += 1
                    case .earn:
                        _ = try await store.earnStar(source: "property")
                        balance += 1
                    case .relaunch:
                        store = harness.makeStore()
                    }
                } catch {
                    balance = before
                }
                harness.secureStore.failingWrite = nil
                if random.bool() {
                    store = harness.makeStore()
                    history.append("relaunch")
                }
                let actual = await store.currentSnapshot().balance
                guard actual == balance else {
                    return XCTFail("balance \(actual), expected \(balance), seed \(run): \(history)")
                }
            }
        }
    }

    /// Spending a Star and getting it back for a failed conversion leaves each pack as it was, so that a later
    /// App Store refund of that pack still takes back all of it.
    func testAFailureRefundReturnsTheStarToItsPack() async throws {
        for run in 0..<150 {
            var random = PropertyRandom(seed: 0x9ACC_0000 + UInt64(run))
            let harness = Harness()
            defer { harness.remove() }
            let store = harness.makeStore()
            for _ in 0..<StarWalletStore.initialInstallBonusStarCount where random.bool() {
                _ = try await store.consumeStar(source: "property")
            }
            let product = random.element(of: StoreProduct.starPacks)
            let granted = try await store.creditPurchase(product: product, transactionID: 7)
            let failures = random.int(1...5)
            for _ in 0..<failures {
                _ = try await store.consumeStar(source: "property")
                _ = try await store.refundStar(source: "property")
            }
            let removed = try await store.revokePurchase(transactionID: 7)
            // Bonus Stars left from before the purchase are spent only after the pack's.
            guard removed == granted else {
                return XCTFail("refund took \(removed) of \(granted) after \(failures) failed conversions, seed \(run)")
            }
        }
    }

    private final class Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StarWalletProperty-\(UUID().uuidString)", isDirectory: true)
        let secureStore = FaultySecureStore()

        func makeStore() -> StarWalletStore {
            StarWalletStore(
                fileURL: directory.appendingPathComponent("wallet.enc"),
                quarantineDirectoryURL: directory.appendingPathComponent("quarantine", isDirectory: true),
                secureStore: secureStore
            )
        }

        func remove() {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private final class FaultySecureStore: StarWalletSecureStoring, @unchecked Sendable {
        enum Write: CaseIterable {
            case integrity, lastSnapshot
        }

        var failingWrite: Write?
        private let key = Data((0..<32).map(UInt8.init))
        private var integrity: StarWalletIntegrityMetadata?
        private var lastSnapshot: StarWalletSnapshot?
        private var bonusGranted = false

        private func fail(_ write: Write) throws {
            if failingWrite == write {
                throw NSError(domain: NSOSStatusErrorDomain, code: -25308)
            }
        }

        func loadOrCreateEncryptionKeyData() throws -> Data { key }
        func loadIntegrityMetadata() throws -> StarWalletIntegrityMetadata? { integrity }
        func saveIntegrityMetadata(_ metadata: StarWalletIntegrityMetadata) throws {
            try fail(.integrity)
            integrity = metadata
        }
        func clearIntegrityMetadata() throws { integrity = nil }
        func loadLastWalletSnapshot() throws -> StarWalletSnapshot? { lastSnapshot }
        func saveLastWalletSnapshot(_ snapshot: StarWalletSnapshot) throws {
            try fail(.lastSnapshot)
            lastSnapshot = snapshot
        }
        func loadInitialBonusGranted() throws -> Bool { bonusGranted }
        func saveInitialBonusGranted() throws { bonusGranted = true }
    }
}
