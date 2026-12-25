/// Keep malformed persisted values out of native sliders and Int conversion.
/// Display only: reading a bad preference never silently rewrites the user's setting.
enum SettingsVolumePolicy {
  static func normalized(_ value: Double) -> Double {
    value.isFinite ? min(1, max(0, value)) : 0.3
  }

  static func percent(_ value: Double) -> Int {
    Int(normalized(value) * 100)
  }
}
