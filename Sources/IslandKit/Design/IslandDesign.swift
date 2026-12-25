import SwiftUI

/// Shared roles for dark application surfaces. The preference is the metadata baseline.
enum IslandDesign {
  enum Space {
    static let xs: CGFloat = 4, sm: CGFloat = 6, md: CGFloat = 8, lg: CGFloat = 12
  }
  static let radius: CGFloat = 12
}

/// Square corners stepped inward on the pixel grid, not a rounded capsule.
struct PixelOutline: Shape {
  func path(in rect: CGRect) -> Path {
    let x = rect.minX, y = rect.minY, w = rect.maxX, h = rect.maxY
    let d = min(2, rect.height / 6, rect.width / 6)
    var path = Path()
    path.move(to: CGPoint(x: x + 2*d, y: y))
    let points: [(CGFloat, CGFloat)] = [(w-2*d,y),(w-2*d,y+d),(w-d,y+d),(w-d,y+2*d),(w,y+2*d),
      (w,h-2*d),(w-d,h-2*d),(w-d,h-d),(w-2*d,h-d),(w-2*d,h),
      (x+2*d,h),(x+2*d,h-d),(x+d,h-d),(x+d,h-2*d),(x,h-2*d),
      (x,y+2*d),(x+d,y+2*d),(x+d,y+d),(x+2*d,y+d)]
    for (a,b) in points {
      path.addLine(to: CGPoint(x:a, y:b))
    }
    path.closeSubpath()
    return path
  }
}
