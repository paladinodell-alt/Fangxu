import AppKit
import SwiftUI

struct GuidePageDots: View {
  let count: Int
  let active: Int

  init(count: Int = 5, active: Int) {
    self.count = count
    self.active = active
  }

  var body: some View {
    HStack(spacing: 8) {
      ForEach(0..<count, id: \.self) { index in
        Circle()
          .fill(index == active ? Color.white : Color.white.opacity(0.28))
          .frame(width: 6, height: 6)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("第 \(active + 1) 页，共 \(count) 页")
  }
}

struct GuideOpening: View {
  let notchSize: CGSize
  let onComplete: () -> Void

  @Environment(\.accessibilityReduceMotion) private var systemReduced
  @State private var startDate = Date()
  @State private var flyStartDate: Date?
  @State private var playedAudio = false
  @State private var isHoveringButton = false
  @State private var flyTask: Task<Void, Never>?

  private var reduced: Bool { systemReduced || flag("quiet") }

  private let titleChars = Array(ProductPresentation.displayName)
  private let scrambleGlyphs = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz0123456789%#/@*+")

  var body: some View {
    GeometryReader { geo in
      TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduced && flyStartDate == nil)) { timeline in
        let now = timeline.date
        let elapsed = reduced ? 6.5 : max(0, now.timeIntervalSince(startDate))
        let flyElapsed = flyStartDate.map { max(0, now.timeIntervalSince($0)) } ?? 0
        let isFlying = flyStartDate != nil
        let isReady = elapsed >= 5.75 && !isFlying

        ZStack {
          backgroundLayer(elapsed: elapsed)

          capsuleLayer(
            canvasSize: geo.size,
            elapsed: elapsed,
            flyElapsed: flyElapsed,
            isFlying: isFlying
          )

          subtitleLayer(
            canvasSize: geo.size,
            elapsed: elapsed,
            flyElapsed: flyElapsed,
            isFlying: isFlying
          )

          VStack(spacing: 0) {
            Spacer()
            startButton(elapsed: elapsed, flyElapsed: flyElapsed, isFlying: isFlying, isReady: isReady)
              .padding(.bottom, 26)
            GuidePageDots(count: 5, active: 0)
              .padding(.bottom, 36)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: geo.size.width, height: geo.size.height)
      }
    }
    .ignoresSafeArea()
    .onAppear {
      startDate = Date()
      flyStartDate = nil
      if !playedAudio {
        playedAudio = true
        if !SoundBank.muted {
          SoundBank.chime("onboarding-ceremony")
        }
      }
    }
    .onDisappear {
      flyTask?.cancel()
      flyTask = nil
      SoundBank.stopCeremony()
    }
  }

  private func backgroundLayer(elapsed: Double) -> some View {
    let lift = smoothstep(0.15, 1.5, elapsed)
    return ZStack {
      Color.black
      LinearGradient(
        colors: [
          Color(white: 0.16).opacity(lift),
          Color(white: 0.08).opacity(lift),
          Color(white: 0.04).opacity(lift),
        ],
        startPoint: .top,
        endPoint: .bottom
      )
    }
    .ignoresSafeArea()
  }

  private func capsuleLayer(
    canvasSize: CGSize,
    elapsed: Double,
    flyElapsed: Double,
    isFlying: Bool
  ) -> some View {
    let appear = smoothstep(0.95, 1.4, elapsed)
    let morph = easeInOutCubic(clamp01((elapsed - 3.1) / 1.45))
    let fly = isFlying ? easeInOutCubic(clamp01(flyElapsed / 1.0)) : 0

    let stageWidth = lerp(390, 340, morph)
    let stageHeight = lerp(85, 68, morph)
    let stageY = lerp(canvasSize.height * 0.55, canvasSize.height * 0.40, morph)

    let targetNotchW = max(160, min(220, notchSize.width))
    let targetNotchH = max(30, min(38, notchSize.height))

    let width = isFlying ? lerp(stageWidth, targetNotchW, fly) : stageWidth
    let height = isFlying ? lerp(stageHeight, targetNotchH, fly) : stageHeight
    let centerY = isFlying ? lerp(stageY, targetNotchH / 2, fly) : stageY

    // Two opposing white light arcs tracing the 390x85 capsule around t = 1.1...3.4s
    let arcOpacity = smoothstep(1.05, 1.35, elapsed) * (1.0 - smoothstep(3.05, 3.65, elapsed))
    let arcTravel = clamp01((elapsed - 1.1) / 2.3)
    let arcHead = 0.06 + arcTravel * 0.62
    let arcLength = 0.18 + 0.10 * sin(arcTravel * .pi)

    // Rainbow flowing glow contour (purple, pink, blue, gold) from t = 3.2s onward
    let rainbowFadeIn = smoothstep(3.15, 3.85, elapsed)
    let rainbowOpacity = isFlying ? rainbowFadeIn * (1.0 - 0.64 * fly) : rainbowFadeIn
    let rainbowAngle = Angle.degrees(reduced ? 28 : (elapsed - 3.15) * 56)

    // Inner icon + monospace decoded brand text
    let contentFadeIn = smoothstep(3.4, 3.95, elapsed)
    let contentOpacity = isFlying ? contentFadeIn * (1.0 - smoothstep(0.0, 0.32, flyElapsed)) : contentFadeIn

    let rainbowGradient = AngularGradient(
      gradient: Gradient(stops: [
        .init(color: Color(red: 0.58, green: 0.34, blue: 0.98), location: 0.00), // purple
        .init(color: Color(red: 0.94, green: 0.35, blue: 0.66), location: 0.25), // pink
        .init(color: Color(red: 0.28, green: 0.56, blue: 0.98), location: 0.52), // blue
        .init(color: Color(red: 0.96, green: 0.72, blue: 0.25), location: 0.78), // gold
        .init(color: Color(red: 0.58, green: 0.34, blue: 0.98), location: 1.00), // purple
      ]),
      center: .center,
      angle: rainbowAngle
    )

    return ZStack {
      // Soft rainbow outer glow
      if rainbowOpacity > 0.001 {
        Capsule()
          .stroke(rainbowGradient, lineWidth: 7)
          .blur(radius: 15)
          .opacity(rainbowOpacity * 0.62)

        Capsule()
          .stroke(rainbowGradient, lineWidth: 3)
          .blur(radius: 5)
          .opacity(rainbowOpacity * 0.85)
      }

      // Black capsule core
      Capsule()
        .fill(
          LinearGradient(
            colors: [Color(white: 0.09), Color.black, Color(white: 0.05)],
            startPoint: .top,
            endPoint: .bottom
          )
        )
        .overlay(
          Capsule()
            .stroke(Color.white.opacity(0.08 * arcOpacity), lineWidth: 1)
        )

      // Opposing white light arcs (g-9.0)
      if arcOpacity > 0.001 {
        OpposingArcStroke(head: arcHead, length: arcLength, opacity: arcOpacity)
        OpposingArcStroke(head: arcHead + 0.5, length: arcLength, opacity: arcOpacity)
      }

      // Crisp rainbow contour rim (g-11.0 & ready.png)
      if rainbowOpacity > 0.001 {
        Capsule()
          .stroke(rainbowGradient, lineWidth: 1.6)
          .opacity(rainbowOpacity)
      }

      // App icon + pixel-style monospace scramble decoding to the display name.
      if contentOpacity > 0.001 {
        HStack(spacing: 12) {
          Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .scaledToFit()
            .frame(width: 28, height: 28)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

          decodedTitleView(elapsed: elapsed)
        }
        .opacity(contentOpacity)
      }
    }
    .frame(width: width, height: height)
    .opacity(appear)
    .position(x: canvasSize.width / 2, y: centerY)
  }

  private func decodedTitleView(elapsed: Double) -> some View {
    let tick = Int(max(0, elapsed) * 16)
    return HStack(spacing: 0.8) {
      ForEach(Array(titleChars.enumerated()), id: \.offset) { idx, ch in
        let lockStep = min(0.35, 1.4 / Double(max(1, titleChars.count - 1)))
        let lockTime = 3.85 + Double(idx) * lockStep
        let isLocked = reduced || ch == " " || elapsed >= lockTime
        let displayChar: String = {
          if isLocked { return String(ch) }
          let hash = abs((tick &* 17 &+ idx &* 31 &+ 7) % scrambleGlyphs.count)
          return String(scrambleGlyphs[hash])
        }()
        Text(displayChar)
          .font(.system(size: min(21, 270 / CGFloat(max(1, titleChars.count))), weight: .medium, design: .monospaced))
          .foregroundStyle(isLocked ? Color.white : Color.white.opacity(0.5))
      }
    }
  }

  private func subtitleLayer(
    canvasSize: CGSize,
    elapsed: Double,
    flyElapsed: Double,
    isFlying: Bool
  ) -> some View {
    let fadeIn = smoothstep(5.45, 6.0, elapsed)
    let fadeOut = isFlying ? (1.0 - smoothstep(0.0, 0.25, flyElapsed)) : 1.0
    let opacity = fadeIn * fadeOut
    let yOffset = canvasSize.height * 0.40 + 34 + 28

    return Text("把真实 AI 编码状态留在屏幕顶部")
      .font(.system(size: 15, weight: .regular))
      .foregroundStyle(Color.white.opacity(0.82))
      .opacity(opacity)
      .position(x: canvasSize.width / 2, y: yOffset)
  }

  private func startButton(
    elapsed: Double,
    flyElapsed: Double,
    isFlying: Bool,
    isReady: Bool
  ) -> some View {
    let fadeIn = smoothstep(5.65, 6.1, elapsed)
    let fadeOut = isFlying ? (1.0 - smoothstep(0.0, 0.22, flyElapsed)) : 1.0
    let opacity = fadeIn * fadeOut

    return Button(action: beginTransition) {
      Text("开始使用")
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(Color.black)
        .frame(width: 220, height: 48)
        .background(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.white.opacity(isHoveringButton ? 0.92 : 1.0))
        )
    }
    .buttonStyle(.plain)
    .onHover { isHoveringButton = $0 }
    .opacity(opacity)
    .disabled(!isReady)
    .allowsHitTesting(isReady)
    .keyboardShortcut(.defaultAction)
    .accessibilityIdentifier("guide-start-button")
  }

  private func beginTransition() {
    guard flyStartDate == nil else { return }
    if reduced {
      onComplete()
      return
    }
    flyStartDate = Date()
    flyTask?.cancel()
    flyTask = Task {
      try? await Task.sleep(for: .seconds(1.0))
      guard !Task.isCancelled else { return }
      await MainActor.run {
        onComplete()
      }
    }
  }
}

private struct OpposingArcStroke: View {
  let head: Double
  let length: Double
  let opacity: Double

  var body: some View {
    let end = head.truncatingRemainder(dividingBy: 1.0)
    let start = end - length
    let segments: [(CGFloat, CGFloat)] =
      start >= 0
      ? [(CGFloat(start), CGFloat(end))]
      : [(CGFloat(1.0 + start), 1.0), (0.0, CGFloat(end))]

    return ZStack {
      ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
        Capsule()
          .trim(from: seg.0, to: seg.1)
          .stroke(Color.white.opacity(0.65 * opacity), style: StrokeStyle(lineWidth: 5, lineCap: .round))
          .blur(radius: 5)

        Capsule()
          .trim(from: seg.0, to: seg.1)
          .stroke(Color.white.opacity(0.95 * opacity), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
      }
    }
  }
}

private func clamp01(_ value: Double) -> Double {
  min(max(value, 0), 1)
}

private func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
  guard edge1 > edge0 else { return x >= edge1 ? 1 : 0 }
  let t = clamp01((x - edge0) / (edge1 - edge0))
  return t * t * (3 - 2 * t)
}

private func easeInOutCubic(_ t: Double) -> Double {
  let x = clamp01(t)
  return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
}

private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: Double) -> CGFloat {
  a + (b - a) * CGFloat(t)
}
