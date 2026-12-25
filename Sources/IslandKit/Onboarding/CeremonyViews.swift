import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Math & Easing

enum CeremonyMath {
  static func clamp01(_ value: Double) -> Double {
    min(1.0, max(0.0, value))
  }

  static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: Double) -> CGFloat {
    let f = CGFloat(clamp01(t))
    return a + (b - a) * f
  }

  static func easeOutCubic(_ t: Double) -> Double {
    let u = 1.0 - clamp01(t)
    return 1.0 - u * u * u
  }

  static func easeInCubic(_ t: Double) -> Double {
    let u = clamp01(t)
    return u * u * u
  }

  static func easeInOutCubic(_ t: Double) -> Double {
    let u = clamp01(t)
    return u < 0.5 ? 4.0 * u * u * u : 1.0 - pow(-2.0 * u + 2.0, 3.0) / 2.0
  }

  static func progress(_ elapsed: Double, start: Double, end: Double) -> Double {
    guard end > start else { return elapsed >= end ? 1.0 : 0.0 }
    return clamp01((elapsed - start) / (end - start))
  }
}

// MARK: - Notch Shape & Vector Marks

struct NotchCeremonyShape: Shape {
  var shoulder: CGFloat
  var bottomCorner: CGFloat

  var animatableData: AnimatablePair<CGFloat, CGFloat> {
    get { AnimatablePair(shoulder, bottomCorner) }
    set {
      shoulder = newValue.first
      bottomCorner = newValue.second
    }
  }

  func path(in rect: CGRect) -> Path {
    let a = max(0, min(shoulder, rect.width * 0.25, rect.height * 0.45))
    let b = max(0, min(bottomCorner, (rect.width - 2 * a) * 0.5, rect.height - a))
    var p = Path()
    p.move(to: .zero)
    p.addLine(to: CGPoint(x: rect.width, y: 0))
    p.addQuadCurve(
      to: CGPoint(x: rect.width - a, y: a),
      control: CGPoint(x: rect.width - a, y: 0)
    )
    p.addLine(to: CGPoint(x: rect.width - a, y: rect.height - b))
    p.addQuadCurve(
      to: CGPoint(x: rect.width - a - b, y: rect.height),
      control: CGPoint(x: rect.width - a, y: rect.height)
    )
    p.addLine(to: CGPoint(x: a + b, y: rect.height))
    p.addQuadCurve(
      to: CGPoint(x: a, y: rect.height - b),
      control: CGPoint(x: a, y: rect.height)
    )
    p.addLine(to: CGPoint(x: a, y: a))
    p.addQuadCurve(
      to: .zero,
      control: CGPoint(x: a, y: 0)
    )
    p.closeSubpath()
    return p
  }
}

/// Crisp vector 6-petal interlocking rosette mark for Codex (transparent background, pure tint).
private struct CodexRosetteMark: View {
  let color: Color
  let size: CGFloat

  var body: some View {
    Canvas { ctx, canvasSize in
      let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
      let r = min(canvasSize.width, canvasSize.height) * 0.44
      let strokeWidth = max(1.15, size * 0.095)
      let petalRadius = r * 0.47
      let orbit = r * 0.45

      for i in 0..<6 {
        let angle = CGFloat(i) * (.pi / 3.0) - .pi / 6.0
        let cx = center.x + cos(angle) * orbit
        let cy = center.y + sin(angle) * orbit
        let loopRect = CGRect(
          x: cx - petalRadius,
          y: cy - petalRadius,
          width: petalRadius * 2,
          height: petalRadius * 2
        )
        let arcStart = Angle(radians: Double(angle - .pi * 0.62))
        let arcEnd = Angle(radians: Double(angle + .pi * 0.62))
        var path = Path()
        path.addArc(
          center: CGPoint(x: loopRect.midX, y: loopRect.midY),
          radius: petalRadius,
          startAngle: arcStart,
          endAngle: arcEnd,
          clockwise: false
        )
        ctx.stroke(
          path,
          with: .color(color),
          style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
        )
      }

      // Inner hexagon ring
      var hex = Path()
      let hexR = r * 0.34
      for i in 0..<6 {
        let angle = CGFloat(i) * (.pi / 3.0)
        let pt = CGPoint(x: center.x + cos(angle) * hexR, y: center.y + sin(angle) * hexR)
        if i == 0 {
          hex.move(to: pt)
        } else {
          hex.addLine(to: pt)
        }
      }
      hex.closeSubpath()
      ctx.stroke(
        hex,
        with: .color(color),
        style: StrokeStyle(lineWidth: strokeWidth * 0.85, lineJoin: .round)
      )
    }
    .frame(width: size, height: size)
  }
}

struct ProviderGlyph: View {
  let provider: String
  let tint: Color
  let size: CGFloat

  var body: some View {
    let lower = provider.lowercased()
    if lower == "codex" || lower.contains("openai") {
      CodexRosetteMark(color: tint, size: size)
    } else if lower.contains("antigravity") {
      Image(systemName: "sparkles")
        .font(.system(size: size * 0.85, weight: .semibold))
        .foregroundStyle(tint)
        .frame(width: size, height: size)
    } else if lower == "dsh" || lower.contains("deepseek") {
      Image(systemName: "cpu.fill")
        .font(.system(size: size * 0.82, weight: .semibold))
        .foregroundStyle(tint)
        .frame(width: size, height: size)
    } else {
      CodexRosetteMark(color: tint, size: size)
    }
  }
}

private struct WarnProgressRing: View {
  let progress: Double
  let color: Color
  let size: CGFloat
  let lineWidth: CGFloat

  var body: some View {
    let clamped = CGFloat(CeremonyMath.clamp01(progress))
    ZStack {
      Circle()
        .stroke(color.opacity(0.24), lineWidth: lineWidth)
      if clamped > 0 {
        Circle()
          .trim(from: 0, to: clamped)
          .stroke(
            color,
            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
          )
          .rotationEffect(.degrees(-90))
      }
    }
    .frame(width: size, height: size)
  }
}

struct CrispCheckmark: Shape {
  func path(in rect: CGRect) -> Path {
    var p = Path()
    p.move(to: CGPoint(x: rect.minX + rect.width * 0.12, y: rect.minY + rect.height * 0.52))
    p.addLine(to: CGPoint(x: rect.minX + rect.width * 0.42, y: rect.maxY - rect.height * 0.14))
    p.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.10, y: rect.minY + rect.height * 0.16))
    return p
  }
}

// MARK: - Root Timeline Container

struct NotchCeremonyRootView: View {
  @ObservedObject var state: CeremonyState

  var body: some View {
    GeometryReader { _ in
      ZStack(alignment: .top) {
        Color.clear
        if let payload = state.payload {
          Group {
            if payload.kind.usesFlipCard {
              TimelineView(.animation(minimumInterval: 1.0 / 30, paused: false)) { timeline in
                FlipCardCeremonyView(payload: payload, elapsed: max(0, timeline.date.timeIntervalSince(payload.startedAt)))
              }
            } else if payload.reduceMotion {
              CompactPillCeremonyView(payload: payload, elapsed: 1)
            } else {
              TimelineView(.animation(minimumInterval: 1.0 / 30, paused: false)) { timeline in
                CompactPillCeremonyView(payload: payload, elapsed: max(0, timeline.date.timeIntervalSince(payload.startedAt)))
              }
            }
          }
          .id(payload.id)
          .accessibilityElement(children: .combine)
          .accessibilityLabel(payload.accessibilitySummary)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
  }
}

// MARK: - Original screen-top one-line reminder, extended for power and notes.
// Preserve the original shape, glow and expansion/collapse timing. Current
// scheduling, true-event validation and non-activating window remain untouched.

struct CompactPillCeremonyView: View {
  let payload: CeremonyPayload
  let elapsed: Double

  private var isSystemAlert: Bool {
    payload.kind.isSystemAlert || payload.kind == .noteReminder
  }

  private var isSystemDanger: Bool {
    payload.kind == .systemDanger
  }

  private var accentColor: Color {
    switch payload.kind {
    case .refill:
      return Color(red: 0.18, green: 0.84, blue: 0.45)
    case .cardExpiry:
      return Color(red: 1.0, green: 0.60, blue: 0.08)
    case .warn:
      return Color(red: 1.0, green: 0.58, blue: 0.06)
    case .systemWarning:
      return Color(red: 0.98, green: 0.68, blue: 0.14)
    case .systemDanger:
      return Color(red: 0.98, green: 0.30, blue: 0.28)
    case .systemRecovery:
      return Color(red: 0.18, green: 0.84, blue: 0.45)
    case .systemInfo:
      return payload.title.contains("充电完成") ? Color(red: 0.18, green: 0.84, blue: 0.45)
        : Color(red: 0.32, green: 0.78, blue: 0.88)
    case .noteReminder:
      return Color(red: 0.66, green: 0.55, blue: 0.96)
    case .cardArrival:
      return Color(red: 0.18, green: 0.84, blue: 0.45)
    }
  }

  private var targetExternalWidth: CGFloat {
    let preferred: CGFloat
    switch payload.kind {
    case .refill: preferred = 272
    case .cardExpiry: preferred = 304
    case .warn: preferred = 272
    case .systemWarning, .systemDanger, .systemRecovery, .systemInfo, .noteReminder: preferred = 312
    case .cardArrival: preferred = 286
    }
    return min(preferred, max(1, payload.metrics.canvasWidth - 24))
  }

  private var wingWidthForNotch: CGFloat {
    switch payload.kind {
    case .refill: return 118
    case .cardExpiry: return 134
    case .warn: return 130
    case .systemWarning, .systemDanger, .systemRecovery, .systemInfo, .noteReminder: return 138
    case .cardArrival: return 120
    }
  }

  private var targetWidth: CGFloat {
    if payload.metrics.hasHardwareNotch {
      let gap = payload.metrics.cutoutWidth + 12
      return max(1, min(payload.metrics.canvasWidth - 24, wingWidthForNotch * 2 + gap + 12))
    }
    return targetExternalWidth
  }

  private var targetHeight: CGFloat {
    payload.metrics.notchHeight
  }

  private var systemSymbolName: String {
    if payload.kind == .noteReminder { return "note.text" }
    if payload.kind == .systemInfo {
      if payload.title.contains("充电完成") { return "battery.100" }
      if payload.title.contains("断开电源") { return "powerplug" }
      if payload.title.contains("接通电源") { return "powerplug.fill" }
      return "battery.100percent.bolt"
    }
    return CeremonyText.systemSymbol(
      provider: payload.provider,
      title: payload.title,
      detail: payload.detail,
      isDanger: isSystemDanger
    )
  }

  private var systemHeadlineText: String {
    if payload.kind == .noteReminder { return payload.title.isEmpty ? "便签提醒" : payload.title }
    if payload.kind == .systemInfo { return payload.title.isEmpty ? "电源状态" : payload.title }
    return CeremonyText.systemHeadline(
      provider: payload.provider,
      title: payload.title,
      detail: payload.detail,
      isDanger: isSystemDanger
    )
  }

  private var systemMetricValueText: String {
    if payload.kind == .noteReminder { return payload.detail.isEmpty ? "查看便签" : "有待处理事项" }
    if payload.kind == .systemInfo { return payload.detail.isEmpty ? "—" : payload.detail }
    return CeremonyText.systemMetricText(
      provider: payload.provider,
      title: payload.title,
      detail: payload.detail,
      isDanger: isSystemDanger
    )
  }

  private var warnDisplay: CeremonyText.WarnDisplay {
    CeremonyText.parseWarnDetail(payload.detail)
  }

  var body: some View {
    let reduce = payload.reduceMotion
    let enterT = reduce
      ? CeremonyMath.progress(elapsed, start: 0.0, end: 0.18)
      : CeremonyMath.easeOutCubic(CeremonyMath.progress(elapsed, start: 0.0, end: 0.34))
    let exitT = reduce
      ? CeremonyMath.progress(elapsed, start: 5.05, end: 5.45)
      : CeremonyMath.easeInCubic(CeremonyMath.progress(elapsed, start: 4.95, end: 5.45))

    let startWidth: CGFloat = min(targetWidth,
      payload.metrics.hasHardwareNotch ? payload.metrics.cutoutWidth + 28 : 128)
    let liveWidth: CGFloat = reduce
      ? targetWidth
      : CeremonyMath.lerp(
        CeremonyMath.lerp(startWidth, targetWidth, enterT),
        startWidth,
        exitT
      )
    let liveHeight: CGFloat = reduce
      ? targetHeight
      : CeremonyMath.lerp(
        CeremonyMath.lerp(max(18, targetHeight * 0.7), targetHeight, enterT),
        max(6, targetHeight * 0.2),
        exitT
      )

    let contentOpacity = CeremonyMath.clamp01(
      CeremonyMath.progress(elapsed, start: 0.08, end: 0.24) * (1.0 - exitT * 1.15)
    )
    let shellOpacity = CeremonyMath.clamp01(
      (reduce ? enterT : CeremonyMath.progress(elapsed, start: 0.0, end: 0.08)) * (1.0 - exitT)
    )

    let glowOpacity: Double = {
      if isSystemAlert {
        // Brief subtle glow right after entry, settling gently until auto-collapse
        let briefPeak = reduce ? 0.0 : 0.42 * exp(-pow((elapsed - 0.32) / 0.48, 2.0))
        let baseGlow = isSystemDanger ? 0.36 : 0.30
        return (baseGlow + briefPeak) * shellOpacity
      } else {
        // Subtle bloom peak at 0.32s then steady glow (refill, cardExpiry, warn)
        let bloom = 1.0 + 0.32 * exp(-pow((elapsed - 0.30) / 0.24, 2.0))
        let pulse = reduce ? 1.0 : (0.90 + 0.10 * sin(elapsed * 2.4))
        return (0.72 * bloom * pulse) * shellOpacity
      }
    }()

    let primaryShadowAlpha = isSystemAlert ? 0.44 : 0.62
    let secondaryShadowAlpha = isSystemAlert ? 0.18 : 0.32
    let primaryShadowRadius: CGFloat = isSystemAlert ? 8 : 10
    let secondaryShadowRadius: CGFloat = isSystemAlert ? 14 : 18

    let shape = NotchCeremonyShape(shoulder: 6, bottomCorner: 12)

    ZStack {
      shape
        .fill(Color.black)

      Group {
        if payload.metrics.hasHardwareNotch { notchWingContent }
        else { externalRowContent }
      }
        .padding(.horizontal, 14)
        .opacity(contentOpacity)
    }
    .frame(width: liveWidth, height: liveHeight)
    .clipShape(shape)
    .overlay(
      shape
        .stroke(
          LinearGradient(
            colors: [
              Color.clear,
              accentColor.opacity(0.52 * glowOpacity),
              accentColor.opacity(0.75 * glowOpacity),
              accentColor.opacity(0.52 * glowOpacity),
              Color.clear,
            ],
            startPoint: .top,
            endPoint: .bottom
          ),
          lineWidth: 0.9
        )
    )
    .shadow(
      color: accentColor.opacity(primaryShadowAlpha * glowOpacity),
      radius: primaryShadowRadius,
      x: 0,
      y: 2
    )
    .shadow(
      color: accentColor.opacity(secondaryShadowAlpha * glowOpacity),
      radius: secondaryShadowRadius,
      x: 0,
      y: isSystemAlert ? 3 : 4
    )
    .scaleEffect(
      x: CGFloat(1.0),
      y: reduce ? CGFloat(1.0) : CGFloat(max(0.05, 1.0 - 0.15 * exitT)),
      anchor: .top
    )
    .opacity(shellOpacity)
    .allowsHitTesting(false)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(payload.accessibilitySummary)
  }

  @ViewBuilder
  private var externalRowContent: some View {
    switch payload.kind {
    case .refill:
      HStack(spacing: 0) {
        HStack(spacing: 6) {
          ProviderGlyph(provider: payload.provider, tint: .white, size: 14)
          Text(payload.provider)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
        }
        Spacer(minLength: 8)
        Text(payload.title.isEmpty ? "额度恢复" : payload.title)
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(Color.white.opacity(0.76))
          .lineLimit(1)
        Spacer(minLength: 8)
        HStack(spacing: 5) {
          Text(payload.detail.isEmpty ? "—" : payload.detail)
            .font(.system(size: 12, weight: .bold, design: .rounded))
            .foregroundStyle(accentColor)
            .lineLimit(1)
          Circle()
            .stroke(accentColor, lineWidth: 1.8)
            .frame(width: 15, height: 15)
        }
      }

    case .cardExpiry:
      HStack(spacing: 0) {
        HStack(spacing: 6) {
          ProviderGlyph(provider: payload.provider, tint: .white, size: 14)
          Text("重置卡")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
        }
        Spacer(minLength: 8)
        Text("即将过期")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(Color.white.opacity(0.78))
          .lineLimit(1)
        Spacer(minLength: 8)
        Text(CeremonyText.expiryCountdownText(expiry: payload.expiry, fallbackDetail: payload.detail))
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(accentColor)
          .lineLimit(1)
      }

    case .warn:
      HStack(spacing: 0) {
        HStack(spacing: 6) {
          ProviderGlyph(provider: payload.provider, tint: .white, size: 14)
          Text(payload.provider)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
        }
        Spacer(minLength: 8)
        Text(payload.title.isEmpty ? "用量预警" : payload.title)
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(Color.white.opacity(0.78))
          .lineLimit(1)
        Spacer(minLength: 8)
        HStack(spacing: 5) {
          Text(warnDisplay.text)
            .font(.system(size: 12, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(accentColor)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
          if let progress = warnDisplay.progress {
            WarnProgressRing(progress: progress, color: accentColor, size: 15, lineWidth: 1.8)
          } else {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.system(size: 11, weight: .bold))
              .foregroundStyle(accentColor)
          }
        }
      }

    case .systemWarning, .systemDanger, .systemRecovery, .systemInfo, .noteReminder:
      HStack(spacing: 0) {
        HStack(spacing: 6) {
          Image(systemName: systemSymbolName)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(accentColor)
          Text(systemHeadlineText)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .truncationMode(.tail)
        }
        Spacer(minLength: 12)
        Text(systemMetricValueText)
          .font(.system(size: 11.5, weight: .semibold, design: .rounded))
          .monospacedDigit()
          .foregroundStyle(accentColor)
          .lineLimit(1)
          .minimumScaleFactor(0.85)
          .truncationMode(.tail)
      }

    case .cardArrival:
      EmptyView()
    }
  }
@ViewBuilder
  private var notchWingContent: some View {
    let gap = payload.metrics.cutoutWidth + 12
    let availableWing = max(0, (targetWidth - gap - 28) / 2)
    HStack(spacing: 0) {
      // Left wing (strictly left of camera)
      HStack(spacing: 5) {
        if isSystemAlert {
          Image(systemName: systemSymbolName)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(accentColor)
          Text(systemHeadlineText)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(availableWing < 95 ? 0.60 : 0.82)
            .truncationMode(.tail)
        } else {
          ProviderGlyph(provider: payload.provider, tint: .white, size: 13)
          switch payload.kind {
          case .refill:
            Text(payload.provider)
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(.white)
              .lineLimit(1)
              .minimumScaleFactor(0.72)
          case .cardExpiry:
            Text("重置卡")
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(.white)
              .lineLimit(1)
              .minimumScaleFactor(0.72)
          case .warn where availableWing < 95:
            Text(payload.provider + " · 预警")
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(.white)
              .lineLimit(1)
              .minimumScaleFactor(0.60)
          default:
            Text(payload.provider)
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(.white)
              .lineLimit(1)
              .minimumScaleFactor(0.72)
          }
        }
      }
      .frame(width: availableWing, alignment: .leading)
      .clipped()

      Spacer()
        .frame(width: gap)

      // Right wing (strictly right of camera)
      HStack(spacing: 5) {
        switch payload.kind {
        case .refill:
          Text(payload.title.isEmpty ? "额度恢复" : payload.title)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.76))
            .lineLimit(1)
            .minimumScaleFactor(availableWing < 95 ? 0.60 : 0.80)
          Text(payload.detail.isEmpty ? "5h" : payload.detail)
            .font(.system(size: 11.5, weight: .bold, design: .rounded))
            .foregroundStyle(accentColor)
            .lineLimit(1)
            .minimumScaleFactor(0.70)
          Circle()
            .stroke(accentColor, lineWidth: 1.7)
            .frame(width: availableWing < 95 ? 11 : 14, height: availableWing < 95 ? 11 : 14)

        case .cardExpiry:
          Text(
            CeremonyText.expiryCountdownText(expiry: payload.expiry, fallbackDetail: payload.detail)
          )
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(accentColor)
          .lineLimit(1)
          .minimumScaleFactor(0.65)

        case .systemWarning, .systemDanger, .systemRecovery, .systemInfo, .noteReminder:
          Text(systemMetricValueText)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(accentColor)
            .lineLimit(1)
            .minimumScaleFactor(0.82)
            .truncationMode(.tail)

        case .warn:
          if availableWing >= 95 {
            Text(payload.title.isEmpty ? "用量预警" : payload.title)
              .font(.system(size: 10.5, weight: .medium))
              .foregroundStyle(Color.white.opacity(0.76))
              .lineLimit(1)
              .minimumScaleFactor(0.65)
          }
          Text(warnDisplay.text)
            .font(.system(size: 11.5, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(accentColor)
            .lineLimit(1)
            .minimumScaleFactor(availableWing < 95 ? 0.65 : 0.82)
            .layoutPriority(1)
          if let progress = warnDisplay.progress {
            WarnProgressRing(progress: progress, color: accentColor, size: availableWing < 95 ? 11 : 14, lineWidth: 1.8)
          } else {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.system(size: 11, weight: .bold))
              .foregroundStyle(accentColor)
          }

        default:
          Text(payload.detail.isEmpty ? "用量预警" : payload.detail)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(accentColor)
            .lineLimit(1)
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(accentColor)
        }
      }
      .frame(width: availableWing, alignment: .trailing)
      .clipped()
    }
    .frame(width: gap + 2 * availableWing)
  }
}
