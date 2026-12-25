import SwiftUI

enum PixelVisualState: Equatable {
  case busy
  case thinking, tool, compact
  case ready
  case done(recent: Bool)
  case approve(highRisk: Bool)
  case ask
  case stalled
  case failed
  case empty

  static func resolve(item: Item?, completedMark: Bool = false) -> Self {
    guard let item else { return .empty }
    switch item.phase {
    case .approve:
      let highRisk = ApprovalRiskAnalyzer.isHighRisk(item)
      return .approve(highRisk: highRisk)
    case .ask:
      return .ask
    case .failed:
      return .failed
    case .done:
      return .done(recent: completedMark)
    case .busy:
      if SessionHealthAnalyzer.stallDuration(for: item) != nil {
        return .stalled
      }
      switch item.work {
      case .thinking: return .thinking
      case .tool: return .tool
      case .compact: return .compact
      case nil: return .busy
      }
    case .ready:
      return .ready
    }
  }

  var animates: Bool {
    switch self {
    case .busy, .thinking, .tool, .compact, .approve, .ask, .stalled: return true
    case .ready, .done, .failed, .empty: return false
    }
  }

  /// Restrained 4-hue palette: Ice Blue (normal), Emerald (done), Warm Amber (attention), Crimson (alert).
  var glowColor: Color {
    switch self {
    case .busy, .thinking, .tool, .compact, .ready: return Color(red: 0.27, green: 0.59, blue: 0.98)
    case .done: return Color(red: 0.28, green: 0.87, blue: 0.50)
    case .approve(let highRisk): return highRisk ? .red : Color(red: 0.98, green: 0.60, blue: 0.22)
    case .ask, .stalled: return Color(red: 0.98, green: 0.64, blue: 0.22)
    case .failed: return .red
    case .empty: return Color(red: 0.36, green: 0.45, blue: 0.58)
    }
  }

  func latticeShade(_ level: Double) -> Color {
    let t = max(0.0, min(1.0, level))
    let lo: (Double, Double, Double)
    let hi: (Double, Double, Double)
    switch self {
    case .busy, .thinking, .tool, .compact, .ready:
      lo = (0.10, 0.35, 0.80); hi = (0.64, 0.88, 1.00)
    case .done:
      lo = (0.10, 0.44, 0.72); hi = (0.50, 0.92, 0.86)
    case .approve(let highRisk):
      if highRisk {
        lo = (0.68, 0.14, 0.16); hi = (1.00, 0.48, 0.48)
      } else {
        lo = (0.76, 0.39, 0.10); hi = (1.00, 0.80, 0.42)
      }
    case .ask, .stalled:
      lo = (0.76, 0.39, 0.10); hi = (1.00, 0.80, 0.42)
    case .failed:
      lo = (0.68, 0.14, 0.16); hi = (1.00, 0.48, 0.48)
    case .empty:
      lo = (0.22, 0.28, 0.38); hi = (0.46, 0.56, 0.70)
    }
    return Color(
      red: lo.0 + (hi.0 - lo.0) * t,
      green: lo.1 + (hi.1 - lo.1) * t,
      blue: lo.2 + (hi.2 - lo.2) * t
    )
  }
}

struct Pixel: View {
  let state: PixelVisualState
  private static let ringIndex = [0, 1, 2, 7, -1, 3, 6, 5, 4]
  private static let ringProfile: [Double] = [1.00, 0.78, 0.52, 0.35, 0.22, 0.00, 0.00, 0.70]

  private static func sampleRingProfile(_ dist: Double) -> Double {
    let wrapped = ((dist.truncatingRemainder(dividingBy: 8.0)) + 8.0).truncatingRemainder(dividingBy: 8.0)
    let i0 = Int(floor(wrapped)) % 8
    let i1 = (i0 + 1) % 8
    let frac = wrapped - floor(wrapped)
    let eased = frac * frac * (3 - 2 * frac)
    return ringProfile[i0] * (1.0 - eased) + ringProfile[i1] * eased
  }

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    let animated = state.animates && !reduceMotion && !flag("quiet")
    if animated {
      TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
        renderFrame(at: timeline.date.timeIntervalSinceReferenceDate, animated: true)
      }
    } else {
      renderFrame(at: 0, animated: false)
    }
  }

  func renderFrame(at t: Double, animated: Bool) -> some View {
    Canvas { ctx, size in
      let side = min(size.width, size.height)
      let cell = side / 3.0
      let baseSq = cell * 0.78
      let startX = (size.width - side) / 2.0
      let startY = (size.height - side) / 2.0

      let isFlowing: Bool
      let speed: Double
      switch state {
      case .thinking:
        isFlowing = animated; speed = 2.0
      case .tool:
        isFlowing = animated; speed = 5.2
      case .compact:
        isFlowing = animated; speed = 0
      case .busy:
        isFlowing = animated; speed = 5.2
      case .approve(let highRisk):
        isFlowing = animated; speed = highRisk ? 6.2 : 2.5
      case .ask:
        isFlowing = animated; speed = 2.5
      default:
        isFlowing = false; speed = 0.0
      }
      let head = isFlowing ? (t * speed).truncatingRemainder(dividingBy: 8.0) : 0.0
      let isStallPulse = (state == .stalled) && animated

      for r in 0..<3 {
        for c in 0..<3 {
          let idx = r * 3 + c
          let level: Double
          if state == .compact && animated {
            let distance = Double(abs(r - 1) + abs(c - 1))
            level = 0.54 + 0.46 * cos(t * 3.8 + distance * 1.8)
          } else if isStallPulse {
            let pulse = 0.25 + 0.75 * (0.5 + 0.5 * sin(t * 2.2))
            level = (1.0 - Double(r + c) / 4.0) * 0.55 + pulse * 0.45
          } else if idx == 4 {
            level = isFlowing ? (0.44 + 0.34 * (0.5 + 0.5 * sin(t * 3.0))) : 0.48
          } else if isFlowing {
            level = Self.sampleRingProfile(head - Double(Self.ringIndex[idx]))
          } else {
            level = 1.0 - Double(r + c) / 4.0
          }

          let scale: Double
          let cornerRatio: Double
          if isFlowing {
            // D1 Crystal Lattice: bright cells expand into crisp squares, dim cells soften into rounded micro-dots
            scale = 0.64 + 0.38 * level
            cornerRatio = 0.46 - 0.32 * level
          } else if state == .empty {
            scale = 0.80
            cornerRatio = 0.20
          } else {
            scale = 0.86 + 0.14 * level
            cornerRatio = 0.18
          }

          let sq = max(1.0, baseSq * scale)
          let cx = startX + CGFloat(c) * cell + cell / 2.0
          let cy = startY + CGFloat(r) * cell + cell / 2.0
          let rect = CGRect(x: cx - sq / 2.0, y: cy - sq / 2.0, width: sq, height: sq)
          ctx.fill(
            Path(roundedRect: rect, cornerRadius: max(0.3, sq * cornerRatio)),
            with: .color(state.latticeShade(level))
          )
        }
      }
    }
    .aspectRatio(1.5, contentMode: .fit)
    .shadow(color: state.glowColor.opacity(state == .empty ? 0.18 : (state.animates ? 0.58 : 0.34)), radius: 2.5)
  }
}

struct PixelStatusGlyph: View {
  let state: PixelVisualState

  // 5x5 pixel bitmaps: 0 = off, 1 = primary, 2 = bright core, 3 = smooth pulsing corner (for busy star)
  private static let busyMap: [Int] = [
    0, 0, 1, 0, 0,
    0, 3, 1, 3, 0,
    1, 1, 2, 1, 1,
    0, 3, 1, 3, 0,
    0, 0, 1, 0, 0,
  ]
  private static let thinkingMap = [
    0,0,0,0,0, 0,0,0,0,0, 1,0,1,0,1, 0,0,0,0,0, 0,0,0,0,0,
  ]
  private static let toolMap = [
    1,0,0,0,0, 0,1,0,0,0, 0,0,2,0,0, 0,1,0,0,0, 1,0,0,2,2,
  ]
  private static let compactMap = [
    1,0,0,0,1, 0,1,0,1,0, 0,2,0,2,0, 0,1,0,1,0, 1,0,0,0,1,
  ]
  private static let readyMap: [Int] = [
    0, 1, 1, 1, 0,
    1, 0, 0, 0, 1,
    1, 0, 0, 0, 1,
    1, 0, 0, 0, 1,
    0, 1, 1, 1, 0,
  ]
  private static let doneMap: [Int] = [
    0, 0, 0, 0, 1,
    0, 0, 0, 1, 0,
    1, 0, 1, 0, 0,
    0, 1, 0, 0, 0,
    0, 0, 0, 0, 0,
  ]
  private static let approveMap: [Int] = [
    0, 0, 1, 0, 0,
    0, 1, 2, 1, 0,
    1, 2, 2, 2, 1,
    0, 1, 2, 1, 0,
    0, 0, 1, 0, 0,
  ]
  private static let askMap: [Int] = [
    0, 1, 1, 1, 0,
    1, 0, 0, 0, 1,
    0, 0, 1, 1, 0,
    0, 0, 0, 0, 0,
    0, 0, 2, 0, 0,
  ]
  private static let stalledMap: [Int] = [
    0, 0, 1, 0, 0,
    0, 1, 2, 1, 0,
    0, 1, 2, 1, 0,
    1, 1, 1, 1, 1,
    0, 0, 0, 0, 0,
  ]
  private static let failedMap: [Int] = [
    1, 0, 0, 0, 1,
    0, 1, 0, 1, 0,
    0, 0, 2, 0, 0,
    0, 1, 0, 1, 0,
    1, 0, 0, 0, 1,
  ]

  private var palette: (main: Color, core: Color, alpha: Double) {
    switch state {
    case .busy, .thinking, .tool, .compact:
      return (Color(red: 0.30, green: 0.64, blue: 1.00), Color(red: 0.84, green: 0.93, blue: 1.00), 1.0)
    case .ready:
      return (Color(red: 0.42, green: 0.72, blue: 1.00), Color(red: 0.73, green: 0.88, blue: 1.00), 0.78)
    case .done(let recent):
      return (
        Color(red: 0.29, green: 0.87, blue: 0.50),
        Color(red: 0.74, green: 0.97, blue: 0.82),
        recent ? 1.0 : 0.85
      )
    case .approve(let highRisk):
      if highRisk {
        return (Color(red: 0.97, green: 0.36, blue: 0.36), Color(red: 1.00, green: 0.84, blue: 0.84), 1.0)
      }
      return (Color(red: 0.98, green: 0.60, blue: 0.22), Color(red: 1.00, green: 0.92, blue: 0.82), 1.0)
    case .ask, .stalled:
      return (Color(red: 0.98, green: 0.64, blue: 0.22), Color(red: 1.00, green: 0.93, blue: 0.82), 1.0)
    case .failed:
      return (Color(red: 0.97, green: 0.44, blue: 0.44), Color(red: 1.00, green: 0.82, blue: 0.82), 1.0)
    case .empty:
      return (.clear, .clear, 0.0)
    }
  }

  var bitmap: [Int] {
    switch state {
    case .busy: return Self.busyMap
    case .thinking: return Self.thinkingMap
    case .tool: return Self.toolMap
    case .compact: return Self.compactMap
    case .ready: return Self.readyMap
    case .done: return Self.doneMap
    case .approve: return Self.approveMap
    case .ask: return Self.askMap
    case .stalled: return Self.stalledMap
    case .failed: return Self.failedMap
    case .empty: return []
    }
  }

  /// Five-row pictograms ending on row 3 (warning/check) otherwise float
  /// above the brand lattice. Anchor their last lit row to the common optical
  /// baseline. The three-dot working indicator is intentionally centred.
  var baselineRowOffset: Int {
    if state == .thinking { return 0 }
    guard let last = bitmap.lastIndex(where: { $0 != 0 }) else { return 0 }
    return 4 - last / 5
  }

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    let animated = state.animates && !reduceMotion && !flag("quiet")
    if animated {
      TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
        renderFrame(at: timeline.date.timeIntervalSinceReferenceDate, animated: true)
      }
    } else {
      renderFrame(at: 0, animated: false)
    }
  }

  func renderFrame(at t: Double, animated: Bool) -> some View {
    Canvas { ctx, size in
      let map = bitmap
      guard map.count == 25 else { return }
      let pal = palette

      let side = min(size.width, size.height)
      let cell = side / 5.0
      let sq = max(0.8, cell * 0.80)
      let corner = max(0.25, sq * 0.18)
      let startX = (size.width - side) / 2.0
      // Three-cell brand lattice is aspect-fit in 15 × 11, so its lit
      // bottom is slightly inset compared with the five-cell glyph canvas.
      // Use a proportional optical inset instead of a screen-dependent pixel.
      let startY = (size.height - side) / 2.0 - (state == .thinking ? 0 : side * 0.06)

      let busyCornerAlpha = animated ? (0.85 * pow(0.5 + 0.5 * sin(t * 3.8), 1.4)) : 0.0
      let overallAlpha: Double
      switch state {
      case .approve(let highRisk) where animated:
        overallAlpha = highRisk
          ? (0.58 + 0.42 * (0.5 + 0.5 * sin(t * 6.4)))
          : (0.72 + 0.28 * (0.5 + 0.5 * sin(t * 3.6)))
      case .ask where animated:
        overallAlpha = 0.72 + 0.28 * (0.5 + 0.5 * sin(t * 3.2))
      case .stalled where animated:
        overallAlpha = 0.46 + 0.54 * (0.5 + 0.5 * sin(t * 2.4))
      default:
        overallAlpha = pal.alpha
      }

      for r in 0..<5 {
        for c in 0..<5 {
          let v = map[r * 5 + c]
          guard v != 0 else { continue }
          let cellAlpha: Double
          switch state {
          case .thinking where animated:
            cellAlpha = 0.62 + 0.38 * cos(t * 4.0 - Double(c) * 1.05)
          case .tool where animated && r == 4 && c >= 3:
            cellAlpha = 0.65 + 0.35 * sin(t * 4.8)
          case .compact where animated:
            cellAlpha = 0.67 + 0.33 * cos(t * 3.8 + Double(abs(c - 2)) * 1.8)
          default:
            cellAlpha = v == 3 ? busyCornerAlpha * overallAlpha : overallAlpha
          }
          let fillColor = (v == 2) ? pal.core : pal.main
          let rect = CGRect(
            x: startX + CGFloat(c) * cell + (cell - sq) / 2.0,
            y: startY + CGFloat(r + baselineRowOffset) * cell + (cell - sq) / 2.0,
            width: sq,
            height: sq
          )
          ctx.fill(
            Path(roundedRect: rect, cornerRadius: corner),
            with: .color(fillColor.opacity(min(1.0, cellAlpha)))
          )
        }
      }
    }
    .shadow(color: state.glowColor.opacity(state == .ready ? 0.35 : 0.65), radius: 2.5)
  }
}
