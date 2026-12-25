import Foundation

final class Usage: ObservableObject {
  static let shared = Usage()
  @Published var values = [String: Double]()
  @Published var quotaRepairReport = QuotaRepairReport()
  var onHostRefresh: (() -> Void)?
}
