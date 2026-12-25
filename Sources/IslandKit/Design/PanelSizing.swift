import SwiftUI
import AppKit
import CoreFoundation

/// Expanded window dimensions in logical points, including the notch safe-top
/// area but excluding the shadow. Collapsed IslandGeometry remains independent.
struct ExpandedPanelSize: Equatable {
  enum Axis: CaseIterable {
    case width, height
    var key: String {
      switch self {
      case .width: return "island.expandedWidth.v2"
      case .height: return "island.expandedHeight.v2"
      }
    }
    var range: ClosedRange<Int> {
      switch self {
      case .width: return 380...1100
      case .height: return 200...850
      }
    }
    var standard: Int { self == .width ? 500 : 250 }
    var title: String { self == .width ? "面板宽度" : "面板高度" }
    func validated(_ value: Int) -> Int {
      guard range.contains(value) else { return standard }
      return value
    }
  }
  static let migrationKey = "island.expandedSizeMigration.v2"
  static let standard = ExpandedPanelSize(width: Axis.width.standard, height: Axis.height.standard)
  let width: Int
  let height: Int

  static func read(_ defaults: UserDefaults) -> Self {
    let width = Axis.width.validated(integer(defaults.object(forKey: Axis.width.key)) ?? Axis.width.standard)
    let height = Axis.height.validated(integer(defaults.object(forKey: Axis.height.key)) ?? Axis.height.standard)
    return .init(width: width, height: height)
  }

  /// Called after the host's legacy-domain migration and before registering defaults.
  /// The old keys are kept intact so rolling back to build 627 cannot double-add its compensation.
  static func migrate(_ defaults: UserDefaults, legacyNotchHeight: CGFloat) {
    if defaults.bool(forKey: migrationKey) {
      // Correct malformed values once while retaining every valid explicit size.
      for axis in Axis.allCases {
        let raw = integer(defaults.object(forKey: axis.key))
        if raw.map({ axis.range.contains($0) }) != true {
          defaults.set(axis.standard, forKey: axis.key)
        }
      }
      return
    }
    let legacyW = integer(defaults.object(forKey: "panelW"))
    let legacyH = integer(defaults.object(forKey: "panelH"))
    var width = Axis.width.standard
    var height = Axis.height.standard
    if let legacyW, (380...1100).contains(legacyW), legacyW != 460 {
      width = Axis.width.validated(legacyW + 40)
    }
    if let legacyH, (200...850).contains(legacyH), legacyH != 250, legacyH != 360 {
      // Preserve a valid explicit old body height plus the selected screen's safe-top;
      // the setting is a total height in the new schema.
      let safeTop = legacyNotchHeight.isFinite ? max(0, min(100, legacyNotchHeight)) : 0
      height = Axis.height.validated(legacyH + Int(safeTop.rounded()))
    }
    for (axis, migratedValue) in [(Axis.width, width), (Axis.height, height)] {
      if let raw = integer(defaults.object(forKey: axis.key)), axis.range.contains(raw) { continue }
      defaults.set(migratedValue, forKey: axis.key)
    }
    defaults.set(true, forKey: migrationKey)
  }

  static func set(_ value: Int, axis: Axis, defaults: UserDefaults) {
    defaults.set(axis.validated(value), forKey: axis.key)
  }

  static func restore(_ defaults: UserDefaults) {
    defaults.set(Axis.width.standard, forKey: Axis.width.key)
    defaults.set(Axis.height.standard, forKey: Axis.height.key)
    defaults.set(true, forKey: migrationKey)
  }

  private static func integer(_ value: Any?) -> Int? {
    guard let n = value as? NSNumber,
          CFGetTypeID(n) != CFBooleanGetTypeID(),
          n.doubleValue.isFinite, n.doubleValue.rounded() == n.doubleValue,
          abs(n.doubleValue) < Double(Int.max) else { return nil }
    return n.intValue
  }

  func effective(on screen: CGRect) -> CGSize {
    .init(width: min(CGFloat(width), max(1, screen.width - 10)),
          height: min(CGFloat(height), max(1, screen.height - 12)))
  }

  func frame(on screen: CGRect) -> CGRect {
    let size = effective(on: screen)
    return .init(x: screen.midX - size.width / 2, y: screen.maxY - size.height,
                 width: size.width, height: size.height)
  }
}
