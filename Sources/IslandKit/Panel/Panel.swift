import SwiftUI

struct IslandShape: Shape {
  static let expandedCorner: CGFloat = 26
  static let expandedSideClearance: CGFloat = 12
  static func shoulder(for corner: CGFloat) -> CGFloat {
    corner == 12 ? IslandGeometry.shoulder : corner * 0.55
  }
  // The visible straight edge begins inside the window by the shape shoulder.
  // Reserve clearance *inside* that edge, not merely inside the window frame.
  static var expandedContentInset: CGFloat {
    ceil(shoulder(for: expandedCorner)) + expandedSideClearance
  }
  var corner: CGFloat
  func path(in r: CGRect) -> Path {
    var p = Path()
    let a = Self.shoulder(for: corner)
    let b = corner
    p.move(to: .zero)
    p.addLine(to: CGPoint(x: r.width, y: 0))
    p.addQuadCurve(to: CGPoint(x: r.width - a, y: a), control: CGPoint(x: r.width - a, y: 0))
    p.addLine(to: CGPoint(x: r.width - a, y: r.height - b))
    p.addQuadCurve(
      to: CGPoint(x: r.width - a - b, y: r.height), control: CGPoint(x: r.width - a, y: r.height))
    p.addLine(to: CGPoint(x: a + b, y: r.height))
    p.addQuadCurve(to: CGPoint(x: a, y: r.height - b), control: CGPoint(x: a, y: r.height))
    p.addLine(to: CGPoint(x: a, y: a))
    p.addQuadCurve(to: .zero, control: CGPoint(x: a, y: 0))
    p.closeSubpath()
    return p
  }
}
struct IslandExpandedHeader: View {
  @ObservedObject var s: Store
  var usageProvider: UsageProviderID? = nil
  var today: UnifiedTodayAggregate? = nil

  private func presentationHeader<Navigation: View>(@ViewBuilder navigation: () -> Navigation) -> some View {
    HStack(spacing: 6) {
      navigation().fixedSize(horizontal: true, vertical: false)
      Spacer(minLength: 2)
      if let today, let usageProvider {
        DailyUsageTokenBadge(today: today, tint: usageProvider.tint, narrow: true)
          .fixedSize(horizontal: true, vertical: false)
        Spacer(minLength: 2)
      }
      HStack(spacing: 8) {
        Button {
          prefs.set(!flag("audio"), forKey: "audio")
          s.objectWillChange.send()
        } label: {
          Image(systemName: flag("audio") ? "speaker.wave.2" : "speaker.slash")
            .font(.system(size: 13, weight: .medium))
        }.help("切换声音")
        Button {
          s.onSettings?()
        } label: {
          Image(systemName: "gearshape")
            .font(.system(size: 13, weight: .medium))
        }.help("设置")
      }.fixedSize().layoutPriority(2)
    }
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      presentationHeader { UnifiedIslandModuleTabs() }
      presentationHeader { UnifiedIslandModuleMenu() }
    }
    .frame(height: 26)
    .buttonStyle(.plain)
    .foregroundStyle(.white.opacity(0.73))
    .contextMenu {
      Button(s.pinned ? "取消固定" : "固定面板") { s.pinned.toggle() }
      Button("收起") { s.onHide?() }
    }
  }
}

struct IslandView: View {
  @ObservedObject var s: Store
  @ObservedObject var deck = IslandDeck.shared
  @ObservedObject var usageState = UnifiedUsageState.shared
  @AppStorage(UnifiedIslandModule.preferenceKey) private var unifiedModule = 0
  @State private var providerSelection = UsageProviderSelection(
    preferred: UsageProviderID(rawValue: str("island.usageProvider")) ?? .codex)
  private var providerObservation: UsageProviderObservation {
    UsageProviderObservation(items: s.all + s.items, snapshot: usageState.snapshot)
  }
  private func cycleUsageProvider() {
    providerSelection.cycle(available: UsageProviderID.available)
  }
  private func compactProjection(now: Date) -> CompactPresentation {
    CompactPresentation.resolve(rows: s.items,
      previous: s.compactLeadKey, allRows: s.all + s.items, snapshot: usageState.snapshot, now: now, privacy: flag("private"),
      showUsage: flag("compactUsage"))
  }
  private func compactQuotaColor(_ remaining: Double) -> Color {
    remaining < 15 ? .red : remaining < 50 ? .orange : .green
  }

  @ViewBuilder private func compactBrand(_ brand: CompactBrand) -> some View {
    icon(brand.rawValue).resizable().scaledToFit().frame(width: 12, height: 12)
      .accessibilityLabel(brand.label)
  }

  @ViewBuilder private func barLeftIndicator(_ presentation: CompactPresentation, frameTime: Double?) -> some View {
    // V3 groups all ordinary work under the original blue three-dot glyph,
    // while keeping the fast original busy lattice flow. The >_ tool is untouched.
    let glyph: PixelVisualState = presentation.visual == .busy ? .thinking : presentation.visual
    HStack(spacing: 4) {
      if let frameTime {
        Pixel(state: presentation.visual).renderFrame(at: frameTime, animated: presentation.visual.animates)
          .frame(width: 15, height: 11)
        if presentation.visual != .empty {
          PixelStatusGlyph(state: glyph).renderFrame(at: frameTime, animated: presentation.visual.animates)
            .frame(width: 11, height: 11)
        }
      } else {
        Pixel(state: presentation.visual).frame(width: 15, height: 11)
        if presentation.visual != .empty {
          PixelStatusGlyph(state: glyph).frame(width: 11, height: 11)
        }
      }
    }.fixedSize()
  }
  @ViewBuilder private func barPrimaryTitle(_ presentation: CompactPresentation) -> some View {
    if let title = presentation.title, !title.isEmpty {
      Text(verbatim: title)
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(presentation.visual == .stalled ? Color.yellow : Color.primary)
        .lineLimit(1).truncationMode(.tail)
        .layoutPriority(0)
    }
  }

  /// The three independent data fields share one fixed-width wing. Missing
  /// values omit their contents; no text can take this space from the right.
  private func compactRight(_ presentation: CompactPresentation, notch: Bool) -> some View {
    HStack(spacing: 3) {
      if let quota = presentation.quota {
        Text(CompactPresentation.quotaText(quota))
          .font(.system(size: notch ? 9 : 10, weight: .semibold))
          .foregroundStyle(compactQuotaColor(quota)).monospacedDigit()
          .accessibilityLabel("5 小时剩余额度 \(CompactPresentation.quotaText(quota))")
      }
      if let rate = presentation.rate {
        Text("\(CompactPresentation.shortRate(rate)) tok/s")
          .foregroundStyle(Color.cyan).monospacedDigit()
          .font(.system(size: notch ? 8.5 : 9.5, weight: .semibold))
          .accessibilityLabel("实时输出 \(CompactPresentation.shortRate(rate)) tok/s")
      }
      if let brand = presentation.brand { compactBrand(brand) }
    }
    .lineLimit(1)
    .fixedSize(horizontal: true, vertical: false)
    .layoutPriority(2)
  }

  var bar: some View { compactBar() }

  // Deterministic source-render frame used by the offline animation QA;
  // nil is the production TimelineView path with Reduce Motion respected.
  func compactBar(frameTime: Double? = nil, now: Date = Date(),
                  presentation supplied: CompactPresentation? = nil,
                  geometry: IslandGeometry? = nil, detailed: Bool? = nil) -> some View {
    let g = geometry ?? s.geometry
    let wide = detailed ?? flag("verbose")
    let presentation = supplied ?? compactProjection(now: now)
    return Group {
      if g.cutout == 0 {
        HStack(spacing: 3) {
          HStack(spacing: 4) {
            barLeftIndicator(presentation, frameTime: frameTime)
            if wide { barPrimaryTitle(presentation) }
            Spacer(minLength: 0)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          compactRight(presentation, notch: false)
            .frame(width: 112, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(width: g.width)
      } else {
        HStack(spacing: 0) {
          HStack(spacing: 4) {
            barLeftIndicator(presentation, frameTime: frameTime)
            if wide { barPrimaryTitle(presentation) }
            Spacer(minLength: 0)
          }
          .padding(.leading, wide ? 16 : 12)
          .frame(width: g.left + IslandGeometry.shoulder, alignment: .leading)
          .clipped()
          Color.clear.frame(width: g.cutout)
          compactRight(presentation, notch: true)
            .padding(.trailing, 9)
            .frame(width: g.right + IslandGeometry.shoulder, alignment: .trailing)
        }
      }
    }.font(.system(size: 11, weight: .semibold)).frame(height: g.height)
  }
  var header: some View {
    IslandExpandedHeader(s: s)
  }
  var body: some View {
    let available = UsageProviderID.available
    let providerDetail = UnifiedIslandModule.resolve(unifiedModule) == .usage
      ? providerSelection.selected.flatMap { available.contains($0) ? $0 : nil } ?? available.first : nil
    VStack(spacing: s.expanded ? IslandDesign.Space.sm : 0) {
      if !s.expanded {
        bar.contentShape(Rectangle()).onTapGesture { s.onShow?() }
      } else if let provider = providerDetail {
        IslandExpandedHeader(s: s, usageProvider: provider, today: usageState.snapshot.today)
        ProviderUsageDashboard(provider: provider, snapshot: usageState.snapshot, s: s,
          onCycle: { cycleUsageProvider() })
      } else {
        header
          GeometryReader { geo in
            ScrollViewReader { proxy in
              ScrollView {
                UnifiedIslandModulesCard()
                  .environment(\.deckCardMinHeight, max(0, geo.size.height - 4))
                  .id("unifiedModulesTop")
                  .padding(.bottom, 4)
              }
              .scrollIndicators(s.effectiveExpandedSize.width < 442 &&
                UnifiedIslandModule.resolve(unifiedModule) == .work ? .visible : .automatic)
              .onAppear {
                DispatchQueue.main.async { proxy.scrollTo("unifiedModulesTop", anchor: .top) }
              }
              .onChange(of: unifiedModule) { _, _ in
                DispatchQueue.main.async { proxy.scrollTo("unifiedModulesTop", anchor: .top) }
              }
            }
          }
      }
    }
    .padding(.horizontal, s.expanded ? IslandShape.expandedContentInset : 0).padding(
      .top, s.expanded ? (s.expandedTopInset ?? (s.geometry.cutout > 0 ? s.geometry.height : 2)) : 0
    ).padding(
      .bottom, s.expanded ? 9 : 0
    )
    .environment(\.moduleMotionSuppressed, s.screenLocked)
    .onAppear {
      providerSelection.observe(providerObservation, available: available)
    }
    .onChange(of: providerObservation) { _, next in
      providerSelection.observe(next, available: available)
    }
    .onChange(of: available) { _, next in
      providerSelection.observe(providerObservation, available: next)
    }
    .onChange(of: providerSelection.selected) { _, selected in
      if let selected { prefs.set(selected.rawValue, forKey: "island.usageProvider") }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .overlay(alignment: .bottom) {
      // Feedback remains visible on every expanded route, including provider details,
      // without changing the window dimensions or disabling underlying controls.
      if s.expanded && !s.feedback.isEmpty {
        Text(s.feedback)
          .font(.system(size:10,weight:.medium))
          .foregroundStyle(Color(red:1,green:0.78,blue:0.47))
          .lineLimit(2).multilineTextAlignment(.center)
          .padding(.horizontal,12).padding(.vertical,6)
          .background(Color(red:0.10,green:0.13,blue:0.16),in:RoundedRectangle(cornerRadius:8))
          .overlay(RoundedRectangle(cornerRadius:8).stroke(Color.orange.opacity(0.35),lineWidth:0.8))
          .padding(.horizontal, IslandShape.expandedContentInset).padding(.bottom,8)
          .allowsHitTesting(false)
          .accessibilityLabel(s.feedback)
      }
    }
    .background {
      IslandPanelBackground(expanded: s.expanded, corner: s.expanded ? IslandShape.expandedCorner : 12)
    }
    .clipShape(IslandShape(corner: s.expanded ? IslandShape.expandedCorner : 12))
    .environment(\.colorScheme, .dark).foregroundStyle(.white)
  }
}
