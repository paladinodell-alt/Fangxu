import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Flip Card Ceremony (cardArrival only)

struct FlipCardCeremonyView: View {
  let payload: CeremonyPayload
  let elapsed: Double

  private var cardTopY: CGFloat {
    if payload.metrics.hasHardwareNotch {
      return max(46, payload.metrics.notchHeight + 10)
    }
    return 46
  }

  private var expandedWidth: CGFloat { min(505, max(1, payload.metrics.canvasWidth - 24)) }

  private var expandedHeight: CGFloat {
    max(249, cardTopY + 136 + 67)
  }

  private var compactWingWidth: CGFloat { 96 }

  private var compactWidth: CGFloat {
    if payload.metrics.hasHardwareNotch {
      let gap = payload.metrics.cutoutWidth + 12
      return min(payload.metrics.canvasWidth - 24, compactWingWidth * 2 + gap + 12)
    }
    return min(286, max(1, payload.metrics.canvasWidth - 24))
  }

  private var compactHeight: CGFloat {
    payload.metrics.notchHeight
  }

  var body: some View {
    let reduce = payload.reduceMotion

    // Stage 1: Expand 0.00 -> 0.62s (matches 0.12s: 440x202, 0.32s: 497x243, 0.62s: 505x249)
    let expandCurve = reduce
      ? 1.0
      : CeremonyMath.clamp01(1.0 - exp(-elapsed * 12.0))

    // Stage 3: Collapse 2.45 -> 3.05s
    let collapseRaw = CeremonyMath.progress(elapsed, start: 2.45, end: 3.05)
    let collapseT = reduce
      ? CeremonyMath.progress(elapsed, start: 2.45, end: 2.70)
      : CeremonyMath.easeInOutCubic(collapseRaw)

    // Stage 5: Exit 5.00 -> 5.50s
    let exitRaw = CeremonyMath.progress(elapsed, start: 5.00, end: 5.50)
    let exitT = reduce
      ? CeremonyMath.progress(elapsed, start: 5.05, end: 5.45)
      : CeremonyMath.easeInCubic(exitRaw)

    // Compute container dimensions
    let startW: CGFloat = payload.metrics.hasHardwareNotch ? payload.metrics.cutoutWidth + 32 : 204
    let startH: CGFloat = compactHeight

    let grownW = CeremonyMath.lerp(startW, expandedWidth, expandCurve)
    let grownH = CeremonyMath.lerp(startH, expandedHeight, expandCurve)

    let midW = CeremonyMath.lerp(grownW, compactWidth, collapseT)
    let midH = CeremonyMath.lerp(grownH, compactHeight, collapseT)

    let liveW = reduce ? midW : CeremonyMath.lerp(midW, startW * 0.72, exitT)
    let liveH = reduce ? midH : CeremonyMath.lerp(midH, 4, exitT)

    let shoulder = CeremonyMath.lerp(12, 6, collapseT)
    let bottomCorner = CeremonyMath.lerp(28, 12, collapseT)
    let containerShape = NotchCeremonyShape(shoulder: shoulder, bottomCorner: bottomCorner)

    // Card 3D flip kinematics (0.00 -> 0.62s)
    let flipRemain = pow(1.0 - CeremonyMath.progress(elapsed, start: 0.0, end: 0.58), 2.15)
    let yAngle: Double = reduce ? 0.0 : 52.0 * flipRemain
    let xAngle: Double = reduce ? 0.0 : -16.0 * flipRemain
    let dropOffset: CGFloat = reduce ? 0.0 : CGFloat(-32.0 * pow(1.0 - CeremonyMath.progress(elapsed, start: 0.0, end: 0.50), 2.3))
    let cardEnterScale: CGFloat = reduce
      ? 1.0
      : CGFloat(0.84 + 0.16 * CeremonyMath.clamp01(1.0 - exp(-elapsed * 9.8)))

    // Card collapse fade-out (first half of collapse)
    let cardFadeOut = 1.0 - CeremonyMath.progress(collapseT, start: 0.0, end: 0.52)
    let cardEnterFade = reduce
      ? CeremonyMath.progress(elapsed, start: 0.0, end: 0.18)
      : CeremonyMath.progress(elapsed, start: 0.0, end: 0.10)
    let cardOpacity = CeremonyMath.clamp01(cardEnterFade * cardFadeOut)
    let cardCollapseScale: CGFloat = reduce ? 1.0 : CeremonyMath.lerp(1.0, 0.35, collapseT)

    // Symbol below card (y = cardTopY + 163 -> 209pt when cardTopY = 46)
    let glyphEnter = CeremonyMath.progress(elapsed, start: 0.34, end: 0.58)
    let glyphOpacity = CeremonyMath.clamp01(glyphEnter * (1.0 - CeremonyMath.progress(collapseT, start: 0.0, end: 0.32)))

    // Compact pill row (second half of collapse)
    let compactOpacity = CeremonyMath.clamp01(
      CeremonyMath.progress(collapseT, start: 0.52, end: 1.0) * (1.0 - exitT * 1.2)
    )

    let shellOpacity = CeremonyMath.clamp01(
      (reduce ? CeremonyMath.progress(elapsed, start: 0.0, end: 0.16) : CeremonyMath.progress(elapsed, start: 0.0, end: 0.06))
        * (1.0 - exitT)
    )

    // Subtle sheen progress across card surface
    let sheenPhase = reduce ? -1.0 : CeremonyMath.progress(elapsed, start: 0.35, end: 1.85)

    ZStack(alignment: .top) {
      containerShape
        .fill(Color.black)

      // Expanded card + bottom indicator
      if cardOpacity > 0.005 || glyphOpacity > 0.005 {
        VStack(spacing: 0) {
          Spacer().frame(height: cardTopY)

          cardView(sheenPhase: sheenPhase)
            .frame(width: min(240, max(1, expandedWidth - 30)), height: 136)
            .scaleEffect(cardEnterScale * cardCollapseScale)
            .rotation3DEffect(
              .degrees(yAngle),
              axis: (x: 0, y: 1, z: 0),
              anchor: .center,
              perspective: 0.42
            )
            .rotation3DEffect(
              .degrees(xAngle),
              axis: (x: 1, y: 0, z: 0),
              anchor: .top,
              perspective: 0.45
            )
            .offset(y: dropOffset)
            .opacity(cardOpacity)

          Spacer().frame(height: 20)

          bottomIndicator
            .scaleEffect(reduce ? 1.0 : CGFloat(0.72 + 0.28 * CeremonyMath.easeOutCubic(glyphEnter)))
            .opacity(glyphOpacity)

          Spacer(minLength: 0)
        }
        .frame(width: expandedWidth, height: expandedHeight, alignment: .top)
      }

      // Collapsed compact pill content
      if compactOpacity > 0.005 {
        collapsedPillRow
          .padding(.horizontal, 14)
          .frame(width: liveW, height: liveH)
          .opacity(compactOpacity)
      }
    }
    .frame(width: liveW, height: liveH, alignment: .top)
    .clipShape(containerShape)
    .overlay(
      containerShape
        .stroke(
          Color.white.opacity(0.06 * shellOpacity),
          lineWidth: 0.6
        )
    )
    .shadow(
      color: Color.black.opacity(0.42 * shellOpacity),
      radius: 20,
      x: 0,
      y: 8
    )
    .opacity(shellOpacity)
  }

  private func cardView(sheenPhase: Double) -> some View {
    SilverResetCard(
      payload: payload,
      sheenPhase: sheenPhase
    )
  }

  private var bottomIndicator: some View {
    CrispCheckmark()
      .stroke(
        Color.white,
        style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
      )
      .frame(width: 19, height: 14)
      .frame(height: 22)
  }

  @ViewBuilder
  private var collapsedPillRow: some View {
    if payload.metrics.hasHardwareNotch {
      let gap = payload.metrics.cutoutWidth + 12
      let wing = max(0, (compactWidth - gap - 28) / 2)
      HStack(spacing: 0) {
        HStack(spacing: 6) {
          MiniCardThumbnail()
        }
        .frame(width: wing, alignment: .leading)
        .clipped()

        Spacer().frame(width: gap)

        HStack(spacing: 6) {
          Text("已到账")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.78))
            .lineLimit(1)
          collapsedRightGlyph
        }
        .frame(width: wing, alignment: .trailing)
        .clipped()
      }
    } else {
      HStack(spacing: 0) {
        MiniCardThumbnail()
        Spacer(minLength: 8)
        Text("已到账")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(Color.white.opacity(0.78))
          .lineLimit(1)
        Spacer(minLength: 8)
        collapsedRightGlyph
      }
    }
  }

  private var collapsedRightGlyph: some View {
    CrispCheckmark()
      .stroke(
        Color.white,
        style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
      )
      .frame(width: 14, height: 10)
  }
}

// MARK: - Silver Brushed Reset Card (cardArrival)

private struct SilverResetCard: View {
  let payload: CeremonyPayload
  let sheenPhase: Double

  var body: some View {
    let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    ZStack {
      // Base silver-white metallic gradient
      LinearGradient(
        stops: [
          .init(color: Color(red: 0.92, green: 0.93, blue: 0.95), location: 0.0),
          .init(color: Color(red: 0.85, green: 0.86, blue: 0.89), location: 0.48),
          .init(color: Color(red: 0.90, green: 0.91, blue: 0.93), location: 1.0),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
      )

      // Subtle diagonal ambient shadow band matching preview keyframe
      LinearGradient(
        stops: [
          .init(color: Color.white.opacity(0.28), location: 0.0),
          .init(color: Color.black.opacity(0.06), location: 0.44),
          .init(color: Color.white.opacity(0.18), location: 0.72),
          .init(color: Color.black.opacity(0.03), location: 1.0),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
      )

      // Brushed horizontal micro-lines
      Canvas { ctx, size in
        let step: CGFloat = 2.0
        var y: CGFloat = 0
        var idx = 0
        while y < size.height {
          let opacity = idx.isMultiple(of: 2) ? 0.028 : 0.012
          ctx.fill(
            Path(CGRect(x: 0, y: y, width: size.width, height: 0.75)),
            with: .color(Color.black.opacity(opacity))
          )
          y += step
          idx += 1
        }
      }

      // Dynamic specular sheen sweep
      if sheenPhase >= 0 && sheenPhase <= 1 {
        let offsetX = CGFloat(-180 + sheenPhase * 420)
        LinearGradient(
          colors: [
            Color.white.opacity(0.0),
            Color.white.opacity(0.42),
            Color.white.opacity(0.0),
          ],
          startPoint: .leading,
          endPoint: .trailing
        )
        .frame(width: 90)
        .rotationEffect(.degrees(22))
        .offset(x: offsetX)
      }

      // Card typography & badges
      VStack(alignment: .leading, spacing: 0) {
        HStack(alignment: .center) {
          HStack(spacing: 6) {
            ProviderGlyph(provider: payload.provider, tint: .white, size: 17)
              .shadow(color: Color.black.opacity(0.16), radius: 1, x: 0, y: 0.5)
            Text(payload.provider)
              .font(.system(size: 15, weight: .bold))
              .foregroundStyle(Color(red: 0.16, green: 0.17, blue: 0.19))
              .lineLimit(1)
          }
          Spacer()
          Text("到账")
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .foregroundStyle(Color(red: 0.45, green: 0.47, blue: 0.50))
        }

        Spacer(minLength: 10)

        Text("重置")
          .font(.system(size: 30, weight: .heavy))
          .foregroundStyle(Color(red: 0.15, green: 0.16, blue: 0.18))
          .lineLimit(1)
          .padding(.bottom, 4)

        HStack(alignment: .firstTextBaseline) {
          Text(CeremonyText.expiryDateText(expiry: payload.expiry, fallbackDetail: payload.detail))
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color(red: 0.30, green: 0.32, blue: 0.36))
            .lineLimit(1)
          Spacer()
          Text("共 \(payload.count) 张")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color(red: 0.30, green: 0.32, blue: 0.36))
            .lineLimit(1)
        }
      }
      .padding(.horizontal, 16)
      .padding(.top, 14)
      .padding(.bottom, 13)
    }
    .clipShape(cardShape)
    .overlay(
      cardShape
        .stroke(
          LinearGradient(
            colors: [
              Color.white.opacity(0.88),
              Color.white.opacity(0.25),
              Color.black.opacity(0.10),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
          ),
          lineWidth: 0.9
        )
    )
    .shadow(color: Color.black.opacity(0.45), radius: 14, x: 0, y: 8)
  }
}

// MARK: - Miniature Card Thumbnail for Collapsed Pill (cardArrival)

private struct MiniCardThumbnail: View {
  private var gradient: LinearGradient {
    LinearGradient(
      colors: [
        Color(red: 0.92, green: 0.93, blue: 0.95),
        Color(red: 0.78, green: 0.80, blue: 0.84),
      ],
      startPoint: .topLeading,
      endPoint: .bottomTrailing
    )
  }

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 2.5, style: .continuous)

    ZStack(alignment: .topLeading) {
      shape.fill(gradient)
      VStack(alignment: .leading, spacing: 2.5) {
        HStack {
          RoundedRectangle(cornerRadius: 0.5)
            .fill(Color.black.opacity(0.45))
            .frame(width: 6, height: 1.5)
          Spacer()
          RoundedRectangle(cornerRadius: 0.5)
            .fill(Color.black.opacity(0.30))
            .frame(width: 3, height: 1.5)
        }
        Spacer(minLength: 0)
        RoundedRectangle(cornerRadius: 0.5)
          .fill(Color.black.opacity(0.65))
          .frame(width: 10, height: 2.2)
      }
      .padding(2.5)
    }
    .frame(width: 22, height: 14)
    .overlay(
      shape.stroke(Color.white.opacity(0.35), lineWidth: 0.5)
    )
  }
}
