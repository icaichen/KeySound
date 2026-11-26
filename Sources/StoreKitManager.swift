import AppKit
import Foundation
import StoreKit

/// Manages Mac App Store In-App Purchases using StoreKit 2.
/// Product IDs must match the In-App Purchases configured in App Store Connect:
/// - `com.keysound.pro` (Non-Consumable: KeySound Pro Pass, +15 AI Sound Credits)
/// - `com.keysound.credits.20` (Consumable: +20 AI Sound Credits)
@MainActor
final class StoreKitManager: ObservableObject {
    static let shared = StoreKitManager()

    static let proProductID = "com.keysound.pro"
    static let topUpProductID = "com.keysound.credits.20"
    static let allProductIDs: [String] = [proProductID, topUpProductID]

    @Published private(set) var products: [Product] = []
    @Published private(set) var isLoadingProducts = false
    @Published private(set) var purchasingProductID: String?
    @Published var statusMessage: String?
    @Published var isError = false

    private var transactionListenerTask: Task<Void, Never>?
    private var deliveringTransactions: Set<UInt64> = []
    private let processedTransactionsKey = "keysound.processedStoreKitTxIds"

    private init() {
        transactionListenerTask = listenForTransactions()
        Task {
            await loadProducts()
            _ = await syncEntitlementsFromAppStore()
        }
    }

    deinit {
        transactionListenerTask?.cancel()
    }

    var proProduct: Product? {
        products.first { $0.id == Self.proProductID }
    }

    var topUpProduct: Product? {
        products.first { $0.id == Self.topUpProductID }
    }

    func loadProducts() async {
        guard !isLoadingProducts else { return }
        isLoadingProducts = true
        defer { isLoadingProducts = false }

        do {
            let fetched = try await Product.products(for: Self.allProductIDs)
            self.products = fetched.sorted { $0.price > $1.price }
        } catch {
            statusMessage = "Unable to load App Store products: \(error.localizedDescription)"
            isError = true
        }
    }

    func purchasePro() async {
        await purchase(productID: Self.proProductID)
    }

    func purchaseTopUp() async {
        await purchase(productID: Self.topUpProductID)
    }

    func purchase(productID: String) async {
        if products.isEmpty {
            await loadProducts()
        }
        guard let product = products.first(where: { $0.id == productID }) else {
            statusMessage = "App Store product (\(productID)) is not available yet. Please try again later."
            isError = true
            return
        }

        purchasingProductID = productID
        statusMessage = nil
        isError = false
        defer { purchasingProductID = nil }

        do {
            NSApp.activate(ignoringOtherApps: true)
            print("[StoreKit] purchasing \(product.id) type=\(product.type) price=\(product.displayPrice)")
            let options: Set<Product.PurchaseOption> = [.appAccountToken(ProManager.shared.storeKitAccountToken)]
            let result: Product.PurchaseResult
            if #available(macOS 15.2, *), let window = NSApp.keyWindow ?? NSApp.mainWindow {
                result = try await product.purchase(confirmIn: window, options: options)
            } else {
                result = try await product.purchase(options: options)
            }
            switch result {
            case .success(let verification):
                await deliverPurchase(verification)
            case .userCancelled:
                break
            case .pending:
                statusMessage = "Purchase is pending approval."
                isError = false
            @unknown default:
                statusMessage = "Unknown purchase state."
                isError = true
            }
        } catch {
            print("[StoreKit] purchase failed for \(productID): \(String(reflecting: error))")
            statusMessage = "Purchase failed: \(error.localizedDescription)"
            isError = true
        }
    }

    func restorePurchases() async {
        statusMessage = nil
        isError = false
        do {
            try await AppStore.sync()
            let restoredPro = await syncEntitlementsFromAppStore()
            if isError { return }
            if restoredPro {
                statusMessage = "Purchases restored. KeySound Pro is active."
                isError = false
            } else {
                statusMessage = "No previous Pro purchase found for this Apple ID."
                isError = false
            }
        } catch {
            statusMessage = "Restore failed: \(error.localizedDescription)"
            isError = true
        }
    }

    private func syncEntitlementsFromAppStore() async -> Bool {
        for await result in Transaction.unfinished {
            await deliverPurchase(result)
        }

        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result,
               transaction.productID == Self.proProductID,
               transaction.revocationDate == nil {
                ProManager.shared.isPro = true
                return true
            }
        }
        return false
    }

    private func listenForTransactions() -> Task<Void, Never> {
        Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                await self.deliverPurchase(result)
            }
        }
    }

    private func deliverPurchase(_ result: VerificationResult<Transaction>) async {
        guard case .verified(let transaction) = result else {
            statusMessage = "Apple could not verify this purchase."
            isError = true
            return
        }
        guard let expectedCredits = [
            Self.proProductID: 15,
            Self.topUpProductID: 20
        ][transaction.productID] else { return }

        if transaction.revocationDate != nil {
            await transaction.finish()
            return
        }
        guard deliveringTransactions.insert(transaction.id).inserted else { return }
        defer { deliveringTransactions.remove(transaction.id) }

        let txID = String(transaction.id)
        let previousKey = "\(txID)-\(Int(transaction.purchaseDate.timeIntervalSince1970))"
        let processed = Set(UserDefaults.standard.stringArray(forKey: processedTransactionsKey) ?? [])
        if processed.contains(previousKey) || processed.contains(txID) {
            if transaction.productID == Self.proProductID { ProManager.shared.isPro = true }
            await transaction.finish()
            return
        }

        do {
            let granted = try await ProManager.shared.syncStoreKitPurchase(
                signedTransaction: result.jwsRepresentation,
                transactionID: txID,
                expectedCredits: expectedCredits
            )
            var delivered = Set(UserDefaults.standard.stringArray(forKey: processedTransactionsKey) ?? [])
            delivered.insert(previousKey)
            UserDefaults.standard.set(Array(delivered), forKey: processedTransactionsKey)
            if transaction.productID == Self.proProductID {
                ProManager.shared.isPro = true
                statusMessage = granted > 0
                    ? "KeySound Pro unlocked! Added \(granted) AI Sound Credits."
                    : "KeySound Pro is active. Your credits are up to date."
            } else {
                statusMessage = granted > 0
                    ? "Top-up applied! Added \(granted) AI Sound Credits."
                    : "This top-up was already applied. Your credits are up to date."
            }
            isError = false
            await transaction.finish()
        } catch {
            statusMessage = "Credit delivery is pending. Use Restore Purchases or reopen KeySound to retry. \(error.localizedDescription)"
            isError = true
        }
    }
}
