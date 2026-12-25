import Foundation

// Formatting shared by the native system dashboard.
enum DeckStatFormatter {
  private static let zhCN = Locale(identifier: "zh_CN")

  private static let intFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.locale = zhCN
    f.numberStyle = .decimal
    f.groupingSeparator = ","
    f.maximumFractionDigits = 0
    return f
  }()

  static func groupedInt(_ value: Int) -> String {
    intFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
  }

  static func bytesUnit(_ bytes: Int64?, scale: Double, digits: Int, unit: String) -> String {
    guard let bytes, bytes >= 0, scale > 0 else { return "—" }
    let val = Double(bytes) / scale
    guard val.isFinite else { return "—" }
    return String(format: "%.\(digits)f%@", val, unit)
  }
}
