import SwiftUI

struct IslandGlassTuning: Codable, Equatable {
  var regular = false
  var behind = false
  var clip = false
  var thick = false
  var top = 1.0
  var bottom = 0.1
  var start = 0.0
  var end = 1.0

  static let key = "island.glass.tuning.v1"
  static func decode(_ data: Data) -> Self {
    guard let t = try? JSONDecoder().decode(Self.self, from: data),
      (0...1).contains(t.top), (0...1).contains(t.bottom),
      t.start >= 0, t.end <= 1, t.end - t.start >= 0.009
    else { return Self() }
    return t
  }

  func gradient(height: CGFloat) -> Gradient {
    let h = max(1, Double(height))
    let band = min(54, min(h * 0.40, max(40, h * 0.38)))
    let knee = max(0.0, min(0.92, (h - band) / h))
    let span = 1 - knee
    let positions = [
      0, knee * 0.85, knee, knee + span * 0.25, knee + span * 0.52, knee + span * 0.78, 1,
    ]
    let base = [1.0, 1, 0.97, 0.76, 0.42, 0.18, 0.10]
    return Gradient(
      stops: zip(positions, base).map { x, a in
        .init(
          color: .black.opacity(bottom + (top - bottom) * ((a - 0.1) / 0.9)),
          location: start + x * (end - start))
      })
  }
}

// User-facing choices are intentionally semantic. The existing encoded tuning
// stays readable so upgrading does not silently change a saved custom appearance.
enum IslandGlassPreset: String, CaseIterable, Identifiable {
  case clear, balanced, dark
  var id: String { rawValue }
  var title: String {
    switch self {
    case .clear: return "清透"
    case .balanced: return "均衡"
    case .dark: return "深色"
    }
  }
  var explanation: String {
    switch self {
    case .clear: return "背景更通透，玻璃感更明显。"
    case .balanced: return "推荐 · 内容清晰，底部保留自然玻璃质感。"
    case .dark: return "背景更暗，亮色桌面下内容更易阅读。"
    }
  }
  var tuning: IslandGlassTuning {
    switch self {
    case .clear: return .init(top: 0.38, bottom: 0.06)
    case .balanced: return .init()
    case .dark: return .init(regular: true, top: 1, bottom: 0.72)
    }
  }
  static func matching(_ data: Data) -> Self? {
    let saved = IslandGlassTuning.decode(data)
    return allCases.first { $0.tuning == saved }
  }
  func encoded() -> Data? { try? JSONEncoder().encode(tuning) }
}

struct GlassSettings: View {
  @AppStorage(IslandGlassTuning.key) private var data = Data()
  @AppStorage("style") private var style = "纯黑"
  private var selected: IslandGlassPreset? { IslandGlassPreset.matching(data) }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        ForEach(IslandGlassPreset.allCases) { preset in
          Button {
            guard let encoded = preset.encoded() else { return }
            data = encoded
          } label: {
            Text(tr(preset.title))
              .font(.system(size: 13, weight: selected == preset ? .semibold : .medium))
              .foregroundStyle(selected == preset ? Color.black : Color.primary)
              .frame(maxWidth: .infinity, minHeight: 34)
              .background(selected == preset ? SettingsPalette.accent : SettingsPalette.control,
                          in: RoundedRectangle(cornerRadius: 8, style: .continuous))
              .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .strokeBorder(SettingsPalette.previewEdge, lineWidth: 0.5)
              }
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(tr(preset.title))
          .accessibilityAddTraits(selected == preset ? .isSelected : [])
        }
      }
      Text(tr(selected?.explanation ?? "原先的外观已保留，选择一个样式即可替换。"))
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if style == "纯黑" || style.isEmpty {
        Text(tr("选择 Liquid Glass 面板材质后生效。"))
          .font(.caption).foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 6)
  }
}
