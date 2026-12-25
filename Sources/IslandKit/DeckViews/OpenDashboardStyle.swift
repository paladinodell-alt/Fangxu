import SwiftUI

/// Shared palette and flexible layout for the three open dashboard modules.
/// Surfaces are opt-in (chart and aggregate summary), rather than an opaque outer card.
enum OpenDashboardStyle {
  static let primary = Color.white.opacity(0.96)
  static let secondary = Color(red: 0.68, green: 0.73, blue: 0.80)
  static let surface = Color(red: 0.082, green: 0.102, blue: 0.129)
  static let track = Color(red: 0.19, green: 0.22, blue: 0.26)
  static let separator = Color.white.opacity(0.12)
  static let green = Color(red: 0.43, green: 0.82, blue: 0.67)
  static let mutedGreen = Color(red: 0.26, green: 0.55, blue: 0.47)
  static let cyan = Color(red: 0.38, green: 0.76, blue: 0.82)
  static let purple = Color(red: 0.66, green: 0.55, blue: 0.98)
  static let blue = Color(red: 0.42, green: 0.65, blue: 0.96)
  static let amber = Color(red: 1.00, green: 0.71, blue: 0.40)
  static let red = Color(red: 0.96, green: 0.45, blue: 0.44)

  static func shortDate(_ date: String) -> String {
    String(date.suffix(5)).replacingOccurrences(of: "-", with: "/")
  }

  static func duration(_ seconds: Double?, fallback: String?) -> String {
    guard let seconds, seconds.isFinite, seconds >= 0,
          seconds / 60 < Double(Int.max) else { return fallback ?? "—" }
    let minutes = Int(seconds / 60)
    return String(format: "%dh %02dm", minutes / 60, minutes % 60)
  }

  static func ratio(_ numerator: Double?, _ denominator: Double?) -> Double? {
    guard let numerator, let denominator, numerator.isFinite,
          denominator.isFinite, denominator > 0 else { return nil }
    let value = numerator / denominator
    return value.isFinite ? value : nil
  }

  static func countdownFraction(_ countdown: DeckCountdownSnapshot) -> Double? {
    ratio(countdown.days.map(Double.init), countdown.cycleDays.map(Double.init))
      .map { min(1, max(0, $0)) }
  }
}

extension View {
  /// Static low-contrast layer: no material sampling, blur or animated backing.
  func openDashboardGlassGroup(padding: CGFloat = 5) -> some View {
    self.padding(padding)
      .moduleGlassSurface(fillOpacity: 0.022, strokeOpacity: 0.07, cornerRadius: 11, lineWidth: 0.5)
  }

  func openDashboardGlassSurface(padding: CGFloat = 8) -> some View {
    self.padding(padding)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .moduleGlassSurface(fillOpacity: 0.045, strokeOpacity: 0.07, cornerRadius: 11, lineWidth: 0.5)
  }
}

/// Proposed height comes from the actual scroll viewport, supplied by IslandView.
/// Layout uses a minimum readable height when the user selects an unusually small panel.
struct OpenDashboardColumns<Leading: View, Trailing: View>: View {
  var leadingFraction: CGFloat = 0.60
  var minimumHeight: CGFloat = 158
  @Environment(\.deckCardMinHeight) private var viewportHeight
  @ViewBuilder var leading: () -> Leading
  @ViewBuilder var trailing: () -> Trailing

  private var columnHeight: CGFloat { max(minimumHeight, viewportHeight > 0 ? viewportHeight : 190) }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      GeometryReader { geometry in
        let width = max(0, geometry.size.width - 23)
        let leftWidth = width * leadingFraction
        HStack(alignment: .top, spacing: 11) {
          leading().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .openDashboardGlassGroup(padding: 4)
            .frame(width: leftWidth, height: geometry.size.height, alignment: .topLeading)
          Rectangle().fill(OpenDashboardStyle.separator).frame(width: 1)
          trailing().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .openDashboardGlassGroup(padding: 4)
            .frame(width: max(0, width - leftWidth), height: geometry.size.height, alignment: .topLeading)
        }
      }
      .frame(minWidth: 410, minHeight: columnHeight, maxHeight: columnHeight)

      // A narrow panel uses the existing dashboard scroller instead of eliding
      // financial amounts or scaling the seven-day chart into illegibility.
      VStack(alignment: .leading, spacing: 12) {
        leading().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .openDashboardGlassGroup(padding: 4)
          .frame(height: columnHeight, alignment: .topLeading)
        Rectangle().fill(OpenDashboardStyle.separator).frame(height: 1)
        trailing().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .openDashboardGlassGroup(padding: 4)
          .frame(height: columnHeight, alignment: .topLeading)
      }
      .frame(maxWidth: .infinity, alignment: .topLeading)
    }
  }

}

struct OpenDashboardProgress: View {
  var fraction: Double?
  let color: Color
  var height: CGFloat = 5

  var body: some View {
    ModuleReveal { revealed, animate in
      GeometryReader { geometry in
        ZStack(alignment: .leading) {
          Capsule().fill(OpenDashboardStyle.track)
          if let fraction, fraction.isFinite, fraction > 0 {
            Capsule().fill(color)
              .frame(width: geometry.size.width * CGFloat(revealed ? min(1, fraction) : 0))
              .animation(ModuleMotion.reveal(enabled: animate), value: revealed)
          }
        }
      }
    }
    .frame(height: height)
    .accessibilityLabel(fraction.map { String(format: "%.1f%%", $0 * 100) } ?? "暂无数据")
  }
}


/// The old detail screens' actual command routes remain available in the unified dashboards.
/// Keeping the command binding here lets the isolated regression intercept rather than trigger device/backend work.
struct OpenDashboardAction: View {
  let command: DockCommand
  let symbol: String
  let title: String
  var enabled = true
  let send: (DockCommand) -> Void

  static func perform(_ command: DockCommand, enabled: Bool, send: (DockCommand) -> Void) {
    guard enabled else { return }
    send(command)
  }

  var body: some View {
    Button {
      Self.perform(command, enabled: enabled, send: send)
    } label: {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(enabled ? OpenDashboardStyle.secondary : OpenDashboardStyle.secondary.opacity(0.45))
        .frame(width: 19, height: 20)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!enabled)
    .help(title)
    .accessibilityLabel(title)
    .accessibilityIdentifier("dashboard-action-\(symbol)")
  }
}
