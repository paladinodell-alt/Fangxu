import AppKit

// The reference body excludes the curved shoulder at each top corner.
struct IslandGeometry: Equatable {
  let cutout: CGFloat, height: CGFloat, left: CGFloat, right: CGFloat
  static let shoulder: CGFloat = 6
  var width: CGFloat { left + cutout + right + 2 * Self.shoulder }
  var offset: CGFloat { (right - left) / 2 }
  static func resolve(_ screen: NSScreen, verbose: Bool, usage: Bool, count: Int) -> Self {
    let gap: CGFloat
    if let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea,
      screen.safeAreaInsets.top > 0
    {
      gap = max(0, r.minX - l.maxX)
    } else {
      gap = 0
    }
    return make(
      gap: gap, top: screen.safeAreaInsets.top, verbose: verbose, usage: usage, count: count,
      manualW: CGFloat(num("notchWidthOffset")), manualH: CGFloat(num("notchHeightOffset")))
  }
  static func make(
    gap: CGFloat, top: CGFloat, verbose: Bool, usage: Bool, count: Int, manualW: CGFloat = 0,
    manualH: CGFloat = 0
  ) -> Self {
    // Offsets are signed points relative to this display, never absolute sizes.
    let dx = min(20, max(-20, manualW))
    let dy = min(12, max(-3, manualH))
    let height = max(1, (top > 0 ? top : 30) + dy)
    let middle = gap > 0 ? max(1, gap + dx) : 0
    if middle == 0 {
      // Flat displays have no camera gap: adjust the body without adding a phantom notch.
      let wing: CGFloat = (verbose ? 164 : 97) + dx / 2
      return .init(cutout: 0, height: height, left: wing, right: wing)
    }
    return .init(
      cutout: middle, height: height, left: verbose ? 104 : 40,
      // Allow the largest compact rate + 100% + 12pt brand with
      // a safe trailing inset outside the rounded body shoulder.
      right: verbose ? 104 : 102)
  }
}
