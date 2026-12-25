import SwiftUI
import AppKit

/// Product identity only. Session and tool pixel glyphs remain separate.
struct FangxuBrandMark: View {
  private static let image: NSImage? = Bundle.main.url(forResource: "fangxu-brand-mark", withExtension: "png")
    .flatMap { NSImage(contentsOf: $0) }

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: 4, style: .continuous)
        .fill(Color(red: 11/255, green: 15/255, blue: 19/255))
      if let image = Self.image {
        Image(nsImage: image).resizable().scaledToFit().padding(1)
      } else {
        // Native path for unbundled SwiftUI QA/previews; same 48pt mark as SVG.
        Canvas { context, size in
          let side = min(size.width, size.height)
          let unit = side / 48
          let x = (size.width - side) / 2, y = (size.height - side) / 2
          func point(_ px: CGFloat, _ py: CGFloat) -> CGPoint {
            CGPoint(x: x + px * unit, y: y + py * unit)
          }
          var arrow = Path()
          arrow.move(to: point(6, 11))
          for p in [(13,11),(32,24),(13,37),(6,37),(23,24)] {
            arrow.addLine(to: point(CGFloat(p.0), CGFloat(p.1)))
          }
          arrow.closeSubpath()
          context.fill(arrow, with: .color(Color(red: 241/255, green: 246/255, blue: 248/255)))
          context.fill(Path(CGRect(x: x + 32*unit, y: y + 31*unit, width: 11*unit, height: 6*unit)),
            with: .color(Color(red: 97/255, green: 193/255, blue: 210/255)))
        }.padding(1)
      }
    }.accessibilityHidden(true)
  }
}
