//
//  IAPManager.swift
//  siyuan-ios
//
//  Created by Vanessa on 2025/3/18.
//

import Foundation
import Iosk
import StoreKit

@available(iOS 15.0, *)
@MainActor
class IAPManager: ObservableObject {
  static let shared = IAPManager()
  private init() {}
  @Published var productID = ["china00", "china02", "00", "02"]  //  需要内购的产品ID数组
  @Published var products: [Product] = []  // 存储从 App Store 获取的内购商品信息
  private var pendingAIOrders: [String: AIPurchaseOrder] = [:]
  private var aiTransactionsInDelivery: Set<UInt64> = []
  private let aiCancellationStorageKey = "siyuan.ai.cancelledAppStoreOrders"
  private var aiCancellationsInDelivery: Set<String> = []

  private struct AIPurchaseOrder: Equatable, Sendable {
    let id: String
    let token: UUID
  }

  private struct AIRechargeReceipt: Decodable {
    let id: String
    let orderState: String
    let transactionId: String
    let creditedUnits: String
  }

  private func notifyAI(
    _ kind: String, productID: String, fields: [String: String] = [:]
  ) {
    let payload = fields.merging(["kind": kind, "productId": productID]) { _, value in value }
    ViewController.syWebView.callAsyncJavaScript(
      "window.dispatchEvent(new CustomEvent('siyuan-ai-appstore', {detail: response}))",
      arguments: ["response": payload], in: nil, in: .page, completionHandler: nil)
  }

  private func currentAIProduct(_ productID: String) async -> Product? {
    guard !self.productID.contains(productID),
      let initialStorefront = await Storefront.current, initialStorefront.countryCode == "CHN",
      let product = try? await Product.products(for: [productID]).first,
      product.id == productID, product.type == .consumable,
      product.price == Decimal(15), product.priceFormatStyle.currencyCode == "CNY",
      let storefront = await Storefront.current, storefront.countryCode == "CHN"
    else { return nil }
    return product
  }

  func loadAIProduct(_ productID: String) async {
    if let product = await currentAIProduct(productID) {
      notifyAI("product", productID: productID, fields: ["price": product.displayPrice])
    } else {
      notifyAI("unavailable", productID: productID)
    }
    await restoreAITransactions()
  }

  private func aiAccountKey(_ productID: String, _ token: UUID) -> String {
    productID + ":" + token.uuidString.suffix(17).lowercased()
  }

  private func reconcileAIOrder(_ productID: String, order: AIPurchaseOrder) async -> String {
    let accountKey = aiAccountKey(productID, order.token)
    let state = await Task.detached {
      Iosk.MobileRefreshAIAppStoreRecharge(order.id, order.token.uuidString.lowercased())
    }.value
    if (state == "CLOSED" || state == "CREDITED" || state == "PAID_UNCREDITED"),
      pendingAIOrders[accountKey] == order {
      pendingAIOrders.removeValue(forKey: accountKey)
    }
    return state
  }

  func refreshAIOrder(_ productID: String, orderID: String, token: UUID) async {
    let state = await reconcileAIOrder(productID, order: AIPurchaseOrder(id: orderID, token: token))
    notifyAI("orderStatus", productID: productID, fields: [
      "id": orderID, "appAccountToken": token.uuidString.lowercased(), "orderState": state,
    ])
    await restoreAITransactions()
  }

  func purchaseAI(_ productID: String, orderID: String, token: UUID, fresh: Bool) async {
    let fields = ["id": orderID]
    let accountKey = aiAccountKey(productID, token)
    let currentOrder = AIPurchaseOrder(id: orderID, token: token)
    if let blocker = pendingAIOrders[accountKey], blocker != currentOrder {
      _ = await reconcileAIOrder(productID, order: blocker)
    }
    if pendingAIOrders[accountKey] != nil {
      let closed = fresh ? await cancelUnlaunchedAIOrder(productID, orderID: orderID, token: token) : false
      await restoreAITransactions()
      let blocker = pendingAIOrders[accountKey]
      notifyAI(
        closed ? "unlaunched" : "pending", productID: productID,
        fields: ["id": orderID, "canRetry": blocker == nil ? "1" : "0",
          "waitingForId": blocker?.id ?? "",
          "waitingForToken": blocker?.token.uuidString.lowercased() ?? ""])
      return
    }
    pendingAIOrders[accountKey] = currentOrder
    for await result in Transaction.unfinished {
      if case .unverified(let transaction, _) = result,
        transaction.productID == productID, transaction.appAccountToken == token {
        notifyAI("pending", productID: productID, fields: fields)
        return
      }
      guard case .verified(let transaction) = result,
        transaction.productID == productID,
        let previousToken = transaction.appAccountToken,
        aiAccountKey(productID, previousToken) == accountKey
      else { continue }
      if previousToken == token {
        _ = await deliverAI(transaction, expectedOrderID: orderID)
        return
      }
      let delivered = await deliverAI(transaction)
      if pendingAIOrders[accountKey] == currentOrder, fresh || delivered {
        pendingAIOrders.removeValue(forKey: accountKey)
      }
      let closed = fresh ? await cancelUnlaunchedAIOrder(productID, orderID: orderID, token: token) : false
      notifyAI(
        closed ? "unlaunched" : (delivered ? "ready" : "pending"), productID: productID,
        fields: ["id": orderID, "canRetry": delivered ? "1" : "0",
          "waitingForToken": previousToken.uuidString.lowercased()])
      return
    }
    guard let product = await currentAIProduct(productID) else {
      if pendingAIOrders[accountKey] == currentOrder {
        pendingAIOrders.removeValue(forKey: accountKey)
      }
      let closed = fresh ? await cancelUnlaunchedAIOrder(productID, orderID: orderID, token: token) : false
      notifyAI(closed ? "productUnavailable" : "pending", productID: productID, fields: fields)
      return
    }
    guard Iosk.MobileAuthorizeAIAppStorePurchase(orderID, token.uuidString.lowercased(), productID)
    else {
      if fresh, Iosk.MobileClaimUnlaunchedAIAppStorePurchase(orderID, token.uuidString.lowercased(), productID) {
        await completeUnpaidAIOrder(productID, order: currentOrder, kind: "retryableFailure")
      } else {
        // 本次恢复没有启动 StoreKit。原单继续核验，释放这次尝试的内存占用。
        if pendingAIOrders[accountKey] == currentOrder {
          pendingAIOrders.removeValue(forKey: accountKey)
        }
        notifyAI("pending", productID: productID, fields: fields)
      }
      return
    }
    do {
      switch try await product.purchase(options: [.appAccountToken(token)]) {
      case .success(let result):
        let transaction = try checkVerified(result)
        guard transaction.productID == productID, transaction.appAccountToken == token else {
          notifyAI("failed", productID: productID, fields: fields)
          return
        }
        _ = await deliverAI(transaction, expectedOrderID: orderID)
      case .pending:
        notifyAI("pending", productID: productID, fields: fields)
      case .userCancelled:
        await completeUnpaidAIOrder(productID, order: currentOrder, kind: "cancelled")
      @unknown default:
        notifyAI("failed", productID: productID, fields: fields)
      }
    } catch {
      if isDefinitiveAIPurchaseFailure(error) {
        await completeUnpaidAIOrder(productID, order: currentOrder, kind: "retryableFailure")
      } else {
        notifyAI("pending", productID: productID, fields: fields)
      }
    }
  }

  private func isDefinitiveAIPurchaseFailure(_ error: Error) -> Bool {
    if let failure = error as? Product.PurchaseError {
      switch failure {
      case .productUnavailable, .purchaseNotAllowed:
        return true
      default:
        return false
      }
    }
    if let failure = error as? StoreKitError {
      switch failure {
      case .userCancelled, .notAvailableInStorefront, .notEntitled:
        return true
      default:
        return false
      }
    }
    return false
  }

  private func completeUnpaidAIOrder(_ productID: String, order: AIPurchaseOrder, kind: String) async {
    let accountKey = aiAccountKey(productID, order.token)
    let hasTransaction = await hasUnfinishedAITransaction(productID, token: order.token)
    guard pendingAIOrders[accountKey] == order else { return }
    if hasTransaction {
      notifyAI("pending", productID: productID, fields: ["id": order.id])
      return
    }
    saveCancelledAIOrder(order.id, order.token)
    await retryCancelledAIOrders()
    if pendingAIOrders[accountKey] == order {
      pendingAIOrders.removeValue(forKey: accountKey)
    }
    notifyAI(kind, productID: productID, fields: [
      "id": order.id, "appAccountToken": order.token.uuidString.lowercased(),
    ])
  }

  private func hasUnfinishedAITransaction(_ productID: String, token: UUID) async -> Bool {
    for await result in Transaction.unfinished {
      let transaction: Transaction
      switch result {
      case .verified(let verified):
        transaction = verified
      case .unverified(let unverified, _):
        transaction = unverified
      }
      if transaction.productID == productID && transaction.appAccountToken == token { return true }
    }
    return false
  }

  @discardableResult
  func cancelUnlaunchedAIOrder(_ productID: String, orderID: String, token: UUID) async -> Bool {
    let hasPendingMatch = {
      self.pendingAIOrders.values.contains { $0.id == orderID || $0.token == token }
    }
    guard !hasPendingMatch() else { return false }
    let hasTransaction = await hasUnfinishedAITransaction(productID, token: token)
    guard !hasTransaction, !hasPendingMatch() else { return false }
    guard Iosk.MobileClaimUnlaunchedAIAppStorePurchase(orderID, token.uuidString.lowercased(), productID)
    else { return false }
    saveCancelledAIOrder(orderID, token)
    Task { await retryCancelledAIOrders() }
    return true
  }

  private func deliverAI(_ transaction: Transaction, expectedOrderID: String? = nil) async -> Bool {
    guard transaction.productType == .consumable, !productID.contains(transaction.productID),
      let token = transaction.appAccountToken,
      aiTransactionsInDelivery.insert(transaction.id).inserted
    else { return false }
    defer { aiTransactionsInDelivery.remove(transaction.id) }
    let transactionID = String(transaction.id)
    let accountToken = token.uuidString.lowercased()
    let response: String? = await Task.detached {
      Iosk.MobileVerifyAIAppStoreTransaction(accountToken, transactionID)
    }.value
    guard let data = response?.data(using: .utf8),
      let receipt = try? JSONDecoder().decode(AIRechargeReceipt.self, from: data),
      !receipt.id.isEmpty, receipt.transactionId == transactionID,
      expectedOrderID == nil || expectedOrderID == receipt.id,
      let units = Int64(receipt.creditedUnits),
      (receipt.orderState == "CREDITED" && units == 1200000000
        || receipt.orderState == "PAID_UNCREDITED" && units == 0)
    else {
      if let expectedOrderID {
        notifyAI("pending", productID: transaction.productID, fields: ["id": expectedOrderID])
      }
      return false
    }
    await transaction.finish()
    let accountKey = aiAccountKey(transaction.productID, token)
    if pendingAIOrders[accountKey]?.token == token {
      pendingAIOrders.removeValue(forKey: accountKey)
    }
    notifyAI("delivery", productID: transaction.productID, fields: [
      "id": receipt.id, "orderState": receipt.orderState, "appAccountToken": accountToken,
    ])
    return true
  }

  func restoreAITransactions() async {
    for await result in Transaction.unfinished {
      if case .verified(let transaction) = result {
        _ = await deliverAI(transaction)
      }
    }
    await retryCancelledAIOrders()
  }

  private func saveCancelledAIOrder(_ orderID: String, _ token: UUID) {
    let preferences = UserDefaults.standard
    var orders = preferences.dictionary(forKey: aiCancellationStorageKey) as? [String: String] ?? [:]
    orders[orderID] = token.uuidString.lowercased()
    preferences.set(orders, forKey: aiCancellationStorageKey)
  }

  private func retryCancelledAIOrders() async {
    let preferences = UserDefaults.standard
    let orders = preferences.dictionary(forKey: aiCancellationStorageKey) as? [String: String] ?? [:]
    for (orderID, token) in orders where aiCancellationsInDelivery.insert(orderID).inserted {
      let confirmed = await Task.detached {
        Iosk.MobileCancelAIAppStoreRecharge(orderID, token)
      }.value
      aiCancellationsInDelivery.remove(orderID)
      if confirmed {
        var remaining =
          preferences.dictionary(forKey: aiCancellationStorageKey) as? [String: String] ?? [:]
        remaining.removeValue(forKey: orderID)
        preferences.set(remaining, forKey: aiCancellationStorageKey)
      }
    }
  }
  // 视图自动加载loadProduct()方法
  func loadProduct() async {
    do {
      // 传入 productID 产品ID数组，调取Product.products接口从App Store返回产品信息
      // App Store会返回对应的产品信息，如果数组中个别产品ID有误，只会返回正确的产品ID的产品信息
      let fetchedProducts = try await Product.products(for: productID)
      if fetchedProducts.isEmpty {  // 判断返回的是否是否为空
        // 抛出内购信息为空的错误,可能是所有的产品ID都不存在，中断执行，不会return返回products产品信息
        throw StoreError.IAPInformationIsEmpty
      }

      self.products = fetchedProducts  // 将获取的内购商品保存到products变量
      print("成功加载产品: \(products)")  // 输出内购商品数组信息
    } catch {
      print("加载产品失败：\(error)")  // 输出报错
    }
  }
  // purchaseProduct：购买商品的方法，返回购买结果
  func purchaseProduct(_ product: Product, uuid: UUID) {
    // 在这里输出要购买的商品id
    print("Purchasing product: \(product.id)")
    Task { @MainActor in
      do {
        let result = try await product.purchase(options: [.appAccountToken(uuid)])
        switch result {
        case .success(let verification):  // 购买成功的情况，返回verification包含交易的验证信息
          let transaction = try checkVerified(verification)  // 验证交易
          savePurchasedState(for: product.id)  // 更新UserDefaults中的购买状态
          await transaction.finish()  // 告诉系统交易完成
          let response = Iosk.MobileVerifyAppStoreTransaction(
            uuid.uuidString, String(transaction.id))
          DispatchQueue.main.asyncAfter(deadline: .now()) {
            ViewController.syWebView.evaluateJavaScript(
              "processIOSPurchaseResponse(" + String(response) + ")")
          }
        case .userCancelled:  // 用户取消交易
          DispatchQueue.main.asyncAfter(deadline: .now()) {
            ViewController.syWebView.evaluateJavaScript("processIOSPurchaseResponse(-10)")
          }
        case .pending:  // 购买交易被挂起
          DispatchQueue.main.asyncAfter(deadline: .now()) {
            ViewController.syWebView.evaluateJavaScript("processIOSPurchaseResponse(-11)")
          }
        default:  // 其他情况
          DispatchQueue.main.asyncAfter(deadline: .now()) {
            ViewController.syWebView.evaluateJavaScript("processIOSPurchaseResponse(-12)")
          }
          throw StoreError.failedVerification  // 购买失败
        }
      } catch {
        print("购买失败：\(error)")
        await resetProduct()  // 购买失败后重置 product 以便允许再次尝试购买
      }
    }
  }
  // 验证购买结果
  func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
    switch result {
    case .unverified:  // unverified校验失败，StoreKit不能确定交易有效
      print("校验购买结果失败")
      throw StoreError.failedVerification
    case .verified(let signedType):  // verfied校验成功
      print("校验购买结果成功")
      return signedType  // StoreKit确认本笔交易信息由苹果服务器合法签署
    }
  }
  // handleTransactions处理所有的交易情况
  func handleTransactions() async {
    for await result in Transaction.updates {
      // 遍历当前所有已完成的交易
      do {
        let transaction = try checkVerified(result)  // 验证交易
        if !productID.contains(transaction.productID) {
          _ = await deliverAI(transaction)
          continue
        }
        // 处理交易，例如解锁内容
        savePurchasedState(for: transaction.productID)
        await transaction.finish()
      } catch {
        print("交易处理失败：\(error)")
      }
    }
  }
  // 当购买失败时，会尝试重新加载产品信息。
  func resetProduct() async {
    self.products = []
    await loadProduct()  // 调取loadProduct方法获取产品信息
  }
  // 保存购买状态到用户偏好设置或其他存储位置
  func savePurchasedState(for productID: String) {
    UserDefaults.standard.set(true, forKey: productID)
    print("Purchased state saved for product: \(productID)")
  }
  // 通过productID检查是否已完成购买
  func loadPurchasedState(for productID: String) -> Bool {
    let isPurchased = UserDefaults.standard.bool(forKey: productID)  // UserDefaults读取购买状态
    print("Purchased state loaded for product: \(productID) - \(isPurchased)")
    return isPurchased  // 返回购买状态
  }
}
// 定义 throws 报错
enum StoreError: Error {
  case IAPInformationIsEmpty
  case failedVerification
}
