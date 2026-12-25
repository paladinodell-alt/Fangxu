import AppKit
import SwiftUI

/// Short, bounded presentation transitions. A date index influences only the
/// first reveal, never the source reading or an ordinary snapshot refresh.
enum ModuleMotion {
  static let revealDuration: Double = 0.23
  static let stagger: Double = 0.025
  static func delay(index: Int) -> Double {
    Double(min(6, max(0, index))) * stagger
  }
  static func reveal(index: Int = 0, enabled: Bool) -> Animation? {
    enabled ? .easeOut(duration: revealDuration).delay(delay(index: index)) : nil
  }
  static func update(enabled: Bool) -> Animation? {
    enabled ? .easeOut(duration: 0.20) : nil
  }
  static func hover(enabled: Bool) -> Animation? {
    enabled ? .easeOut(duration: 0.12) : nil
  }
  static func permitsAnimation(reduceMotion: Bool, quiet: Bool, suppressed: Bool) -> Bool {
    !reduceMotion && !quiet && !suppressed
  }
  /// Pure timing projection for bounded, ordered reveal regression. SwiftUI
  /// supplies its own ease-out interpolation; here only the timeline is tested.
  static func timelineProgress(elapsed: Double, index: Int, enabled: Bool) -> Double {
    if !enabled { return 1 }
    guard elapsed.isFinite else { return 1 }
    return min(1, max(0, (elapsed - delay(index: index)) / revealDuration))
  }
}

private struct ModuleMotionSuppressedKey: EnvironmentKey {
  static let defaultValue = false
}

#if ISLAND_TEST
private struct ModuleMotionAuditEnabledKey: EnvironmentKey {
  static let defaultValue = false
}
extension EnvironmentValues {
  var moduleMotionAuditEnabled: Bool {
    get { self[ModuleMotionAuditEnabledKey.self] }
    set { self[ModuleMotionAuditEnabledKey.self] = newValue }
  }
}
#endif

extension EnvironmentValues {
  var moduleMotionSuppressed: Bool {
    get { self[ModuleMotionSuppressedKey.self] }
    set { self[ModuleMotionSuppressedKey.self] = newValue }
  }
}

/// Mounted once per visible chart/ring group. Task.yield admits a first frame
/// without a timer; SwiftUI owns the short, cancellable property animation.
/// Suppression completes immediately, and changing a snapshot never resets it.
struct ModuleReveal<Content: View>: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.moduleMotionSuppressed) private var suppressed
  @State private var revealed = false
  #if ISLAND_TEST
  @Environment(\.moduleMotionAuditEnabled) private var auditEnabled
  #endif
  @ViewBuilder var content: (Bool, Bool) -> Content

  private var allowed: Bool {
    #if ISLAND_TEST
    guard auditEnabled else { return false } // Static audits capture final values.
    #endif
    return ModuleMotion.permitsAnimation(reduceMotion: reduceMotion, quiet: flag("quiet"), suppressed: suppressed)
  }

  var body: some View {
    content(revealed || !allowed, allowed)
      .transaction { if !allowed { $0.disablesAnimations = true; $0.animation = nil } }
      .task { @MainActor in
        if !allowed { finishImmediately(); return }
        guard !revealed else { return }
        await Task.yield()
        guard !Task.isCancelled else { return }
        revealed = true
      }
      .onChange(of: allowed) { _, active in
        if !active { finishImmediately() }
      }
      .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in
        finishImmediately()
      }
      .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
        finishImmediately()
      }
      .onDisappear {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { revealed = false }
      }
  }

  private func finishImmediately() {
    var transaction = Transaction(animation: nil)
    transaction.disablesAnimations = true
    withTransaction(transaction) { revealed = true }
  }
}

private struct ModuleGlassSurface: ViewModifier {
  var fillOpacity: Double
  var strokeOpacity: Double
  var cornerRadius: CGFloat
  var lineWidth: CGFloat
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.moduleMotionSuppressed) private var suppressed
  @State private var hovered = false

  private var hoverAllowed: Bool {
    ModuleMotion.permitsAnimation(reduceMotion: reduceMotion, quiet: flag("quiet"), suppressed: suppressed)
  }

  func body(content: Content) -> some View {
    content
      .background(Color.white.opacity(fillOpacity + (hovered ? 0.022 : 0)),
        in: RoundedRectangle(cornerRadius: cornerRadius))
      .overlay {
        RoundedRectangle(cornerRadius: cornerRadius)
          .strokeBorder(Color.white.opacity(strokeOpacity + (hovered ? 0.04 : 0)), lineWidth: lineWidth)
          .allowsHitTesting(false)
      }
      .contentShape(RoundedRectangle(cornerRadius: cornerRadius))
      .onHover { inside in
        withAnimation(ModuleMotion.hover(enabled: hoverAllowed)) { hovered = inside }
      }
      .onDisappear { hovered = false }
  }
}

extension View {
  /// No padding/material/blur is introduced; existing group geometry is kept.
  func moduleGlassSurface(fillOpacity: Double = 0.045, strokeOpacity: Double = 0.085,
                          cornerRadius: CGFloat = 12, lineWidth: CGFloat = 0.7) -> some View {
    modifier(ModuleGlassSurface(fillOpacity: fillOpacity, strokeOpacity: strokeOpacity,
      cornerRadius: cornerRadius, lineWidth: lineWidth))
  }
}
