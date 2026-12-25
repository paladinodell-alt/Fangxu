import Foundation
import SwiftUI

enum UnifiedIslandModule: Int, CaseIterable {
  case usage = 0, work = 1, system = 3, notes = 5
  static let preferenceKey = "island.unifiedModule"
  static let openingPreferenceKey = "island.expandedDefaultModule"
  static let rememberLast = -1
  static func openingModule(in defaults: UserDefaults) -> Self? {
    guard let raw = defaults.object(forKey: openingPreferenceKey) as? Int else { return nil }
    return Self(rawValue: raw)
  }
  static func resolve(_ raw: Int) -> Self { Self(rawValue: raw) ?? .usage }
  var tint: Color {
    switch self {
    case .usage: return Color(red:0.38,green:0.76,blue:0.82)
    case .work: return Color(red:0.42,green:0.80,blue:0.66)
    case .system: return Color(red:0.65,green:0.55,blue:0.98)
    case .notes: return Color(red:0.94,green:0.71,blue:0.43)
    }
  }
  var title: String {
    switch self {
    case .usage: return "Token"
    case .work: return "工时"
    case .system: return "系统"
    case .notes: return "便签"
    }
  }
}

struct UnifiedIslandModuleTabs: View {
  @ObservedObject var alertCenter = IslandAlertCenter.shared
  @AppStorage(UnifiedIslandModule.preferenceKey) private var module = 0

  var body: some View {
    HStack(spacing: 1) {
      ForEach(UnifiedIslandModule.allCases, id: \.rawValue) { tab in
        moduleChip(tab, active: UnifiedIslandModule.resolve(module) == tab) {
          module = tab.rawValue
        }
        .accessibilityAddTraits(UnifiedIslandModule.resolve(module) == tab ? [.isSelected] : [])
      }
    }
    .padding(2)
    .background(Color(red:0.082,green:0.102,blue:0.129), in: Capsule())
    .onAppear {
      if UnifiedIslandModule(rawValue: module) == nil { module = UnifiedIslandModule.usage.rawValue }
    }
  }

  private func moduleChip(_ tab: UnifiedIslandModule, active: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(tab.title)
        .font(.system(size: 10, weight: active ? .semibold : .medium))
        .foregroundStyle(active ? tab.tint : Color(red:0.66,green:0.71,blue:0.78))
        .frame(width:tab == .usage ? 38 : 32,height:18)
        .background(active ? Color(red:0.19,green:0.23,blue:0.27) : Color.clear, in: Capsule())
        .overlay(alignment: .topTrailing) {
          if tab == .system && alertCenter.preferences.enabled && !alertCenter.activeAlerts.isEmpty {
            Circle().fill(alertCenter.activeAlerts.contains { $0.severity == .danger } ? Color.red : Color.orange)
              .frame(width:5,height:5).offset(x:1,y:-1)
              .accessibilityLabel("系统有状态提醒")
          }
        }
    }
    .buttonStyle(.plain)
    .contentShape(Rectangle())
  }
}

/// Compact first-level dashboard navigator when the full tab strip cannot fit.
struct UnifiedIslandModuleMenu: View {
  @ObservedObject var alertCenter = IslandAlertCenter.shared
  @AppStorage(UnifiedIslandModule.preferenceKey) private var module = 0

  private var alertColor: Color? {
    guard alertCenter.preferences.enabled, !alertCenter.activeAlerts.isEmpty else { return nil }
    return alertCenter.activeAlerts.contains { $0.severity == .danger } ? .red : .orange
  }

  var body: some View {
    Menu {
      ForEach(UnifiedIslandModule.allCases, id: \.rawValue) { tab in
        Button { module = tab.rawValue } label: {
          if UnifiedIslandModule.resolve(module) == tab {
            Label(tab.title, systemImage: "checkmark")
          } else { Text(tab.title) }
        }
      }
    } label: {
      HStack(spacing: 4) {
        if let alertColor {
          Circle().fill(alertColor).frame(width: 5, height: 5)
            .accessibilityLabel("系统有状态提醒")
        }
        Text(UnifiedIslandModule.resolve(module).title)
          .foregroundStyle(UnifiedIslandModule.resolve(module).tint)
        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
      }
      .font(.system(size: 10, weight: .medium))
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background(ProviderUsageTheme.card, in: Capsule())
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("切换板块")
    .accessibilityLabel("切换板块")
    .accessibilityIdentifier("choose-dashboard-module")
  }
}

struct UnifiedIslandModulesCard: View {
  @AppStorage(UnifiedIslandModule.preferenceKey) private var module = 0

  var body: some View {
    VStack(spacing: 8) {
      switch UnifiedIslandModule.resolve(module) {
      case .usage:
        // The IslandView normally routes directly to an enabled provider.
        // If all are disabled, show only an honest empty state with navigation intact.
        VStack(spacing: 8) {
          Text("未启用用量来源").font(.system(size: 13, weight: .medium))
          Text("请在设置中启用所需智能体及其用量明细页。")
            .font(.system(size: 10)).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
          .padding(.vertical, 24)
      case .work: UnifiedWorkCountdownCard()
      case .system: UnifiedSystemMonitorCard()
      case .notes: DeckNotesSection(deck: IslandDeck.shared)
      }
    }
  }
}
