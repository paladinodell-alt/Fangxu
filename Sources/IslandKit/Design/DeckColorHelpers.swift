import AppKit
import SwiftUI

func deckIsValidHexColor(_ hex: String) -> Bool {
  guard hex.count == 7, hex.first == "#" else { return false }
  return hex.dropFirst().allSatisfy { $0.isHexDigit }
}

func deckIsValid32Hex(_ value: String) -> Bool {
  value.count == 32 && value.allSatisfy { $0.isHexDigit }
}

func deckHexColor(_ hex: String) -> Color {
  guard hex.count == 7, hex.first == "#", let n = UInt32(hex.dropFirst(), radix: 16) else {
    return .white
  }
  return Color(
    red: Double((n >> 16) & 255) / 255,
    green: Double((n >> 8) & 255) / 255,
    blue: Double(n & 255) / 255
  )
}
