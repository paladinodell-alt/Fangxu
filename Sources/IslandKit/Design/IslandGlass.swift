import AppKit
import SwiftUI

struct IslandPanelBackground: View {
  let expanded: Bool
  let corner: CGFloat

  @AppStorage("style") private var panelStyle = "纯黑"
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  private var useLiquidGlass: Bool {
    expanded && !panelStyle.isEmpty && panelStyle != "纯黑" && !reduceTransparency
  }

  var body: some View {
    if useLiquidGlass {
      ZStack {
        IslandGlassHitBacking(corner: corner)
        IslandLiquidGlassSurface(corner: corner)
      }
    } else {
      Color.black
    }
  }
}

/// A very faint, shaped backing keeps the glass a genuine window surface
/// even when the material compositor or a legacy custom dim amount is clear.
/// The empty tap is on the background only, behind all real SwiftUI controls.
/// Rounded corners remain transparent, and this surface never becomes an
/// accessibility element. No new mouse monitor or window activation.
struct IslandGlassHitBacking: View {
  let corner: CGFloat
  var body: some View {
    let shape = IslandShape(corner: corner)
    shape.fill(Color.black.opacity(0.025))
      .contentShape(shape)
      .onTapGesture {}
      .accessibilityHidden(true)
  }
}

private struct IslandLiquidGlassSurface: View {
  let corner: CGFloat

  @AppStorage(IslandGlassTuning.key) private var data = Data()
  private var tuning: IslandGlassTuning { IslandGlassTuning.decode(data) }
  @ViewBuilder private func material(_ shape: IslandShape) -> some View {
    if #available(macOS 26.0, *) {
      Color.clear.glassEffect(tuning.regular ? Glass.regular : Glass.clear, in: shape)
    } else {
      LegacyBehindWindowGlass(regular: tuning.regular)
    }
  }
  var body: some View {
    let shape = IslandShape(corner: corner)
    let t = tuning
    GeometryReader { proxy in
      let h = max(proxy.size.height, 1)
      let fadeStart = max(0.0, min(0.92, (h - min(54.0, min(h * 0.40, max(40.0, h * 0.38)))) / h))
      let span = 1 - fadeStart
      let rimStart = max(0.0, fadeStart - min(0.08, 12.0 / h))
      let dim = LinearGradient(gradient: t.gradient(height: h), startPoint: .top, endPoint: .bottom)
      ZStack {
        if t.behind { dim }
        if t.clip { material(shape).clipShape(shape) } else { material(shape) }
        if !t.behind { dim }
        shape
          .stroke(
            LinearGradient(
              stops: [
                .init(color: .clear, location: 0.0),
                .init(color: .clear, location: rimStart),
                .init(color: .white.opacity(0.07), location: min(1.0, fadeStart + span * 0.28)),
                .init(color: .white.opacity(0.17), location: min(1.0, fadeStart + span * 0.72)),
                .init(color: .white.opacity(0.28), location: 1.0),
              ],
              startPoint: .top,
              endPoint: .bottom
            ),
            lineWidth: t.thick ? 2.8 : 1.4
          )
      }
    }
    .clipShape(shape)
    .allowsHitTesting(false)
  }
}

private struct LegacyBehindWindowGlass: NSViewRepresentable {
  let regular: Bool
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.material = regular ? .hudWindow : .underWindowBackground
    view.blendingMode = .behindWindow
    view.state = .active
    view.appearance = NSAppearance(named: .darkAqua)
    return view
  }

  func updateNSView(_ view: NSVisualEffectView, context: Context) {
    view.material = regular ? .hudWindow : .underWindowBackground
    view.blendingMode = .behindWindow
    view.state = .active
    view.appearance = NSAppearance(named: .darkAqua)
  }
}

struct IslandStyleSegmentedControl: View {
  @AppStorage("style") private var style = "纯黑"
  var onChange: (() -> Void)? = nil

  private var current: String {
    !style.isEmpty && style != "纯黑" ? "Liquid Glass" : "纯黑"
  }

  var body: some View {
    HStack(spacing: 0) {
      segment(value: "纯黑", title: tr("纯黑"))
      segment(value: "Liquid Glass", title: "Liquid Glass")
    }
    .padding(2)
    .frame(width: 204, height: 28)
    .background(
      Color.white.opacity(0.09),
      in: RoundedRectangle(cornerRadius: 8, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
    )
  }

  private func segment(value: String, title: String) -> some View {
    let selected = current == value
    return Button {
      guard current != value else { return }
      withAnimation(.easeInOut(duration: 0.18)) {
        style = value
      }
      prefs.set(value, forKey: "style")
      onChange?()
    } label: {
      Text(title)
        .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
        .foregroundStyle(selected ? .white : .white.opacity(0.84))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
          selected ? Color(red: 0.04, green: 0.52, blue: 1.0) : Color.clear,
          in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(title)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}
