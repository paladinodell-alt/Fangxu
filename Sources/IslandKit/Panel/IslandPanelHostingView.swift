import AppKit
import SwiftUI

/// Expanded-window hit region in the same top-left logical coordinates as
/// IslandShape. The hardware notch is absent from actionable content.
enum IslandPanelHitRegion {
  static func contains(_ point: CGPoint, size: CGSize, physicalNotch: CGRect? = nil) -> Bool {
    guard size.width > 0, size.height > 0,
          CGRect(origin: .zero, size: size).contains(point),
          physicalNotch?.contains(point) != true else { return false }
    return IslandShape(corner: IslandShape.expandedCorner)
      .path(in: CGRect(origin: .zero, size: size)).contains(point)
  }
}

/// The window itself remains nonactivating and transparent outside its visible
/// shape. A blank point inside the expanded glass still belongs to this host,
/// even if SwiftUI has no control, text, or material hit target at that point.
final class IslandPanelHostingView: NSHostingView<IslandView> {
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard rootView.s.expanded else { return super.hitTest(point) }
    let local = convert(point, from: superview)
    let topLeft = CGPoint(x: local.x - bounds.minX,
      y: isFlipped ? local.y - bounds.minY : bounds.maxY - local.y)
    let notch: CGRect?
    if let screen = window?.screen,
       screen.safeAreaInsets.top > 0,
       let left = screen.auxiliaryTopLeftArea,
       let right = screen.auxiliaryTopRightArea,
       right.minX > left.maxX {
      // ExpandedPanelSize centers the panel on the display. Use the measured
      // hardware gap, not the user's compact-bar width/height offsets.
      let gap = right.minX - left.maxX
      notch = CGRect(x: (bounds.width-gap)/2, y: 0,
        width: gap, height: screen.safeAreaInsets.top)
    } else { notch = nil }
    guard IslandPanelHitRegion.contains(topLeft, size: bounds.size, physicalNotch: notch)
      else { return nil }
    // Preserve SwiftUI and native child-control dispatch. Only a missing target
    // is filled, so selection, editing, scrolling, and menu controls remain native.
    return super.hitTest(point) ?? self
  }
}
