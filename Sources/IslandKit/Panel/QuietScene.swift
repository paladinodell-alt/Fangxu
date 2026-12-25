import Intents
import SwiftUI

enum QuietScene {
  static var focus: Bool {
    guard flag("quietFocus") else { return false }
    let center = INFocusStatusCenter.default
    return center.authorizationStatus == .authorized && center.focusStatus.isFocused == true
  }
  static func muted(focus: Bool, locked: Bool, mirror: Bool, quietLock: Bool, quietMirror: Bool) -> Bool {
    focus || (locked && quietLock) || (mirror && quietMirror)
  }
  static func verify() {
    for mask in 0..<32 {
      let mute = muted(focus:mask & 1 != 0,locked:mask & 2 != 0,mirror:mask & 4 != 0,
                       quietLock:mask & 8 != 0,quietMirror:mask & 16 != 0)
      precondition(mute == (mask & 1 != 0 || mask & 10 == 10 || mask & 20 == 20))
    }
    print("32 focus, lock, display sleep and mirror policy combinations passed")
  }
}

extension SettingsView {
  var focusOption: some View {
    HStack {
      label("专注模式", "系统共享专注状态时，暂停普通提醒卡片、横幅和提示音；危险警报仍按规则处理。")
      Spacer()
      Toggle("专注模式", isOn:Binding(
        get: { flag("quietFocus") },
        set: { value in
          guard value else { prefs.set(false,forKey:"quietFocus"); refresh(); return }
          INFocusStatusCenter.default.requestAuthorization { status in
            DispatchQueue.main.async {
              let ok = status == .authorized
              prefs.set(ok,forKey:"quietFocus")
              message = ok ? "" : "未获得专注状态授权，其他静默设置仍可使用。"
              refresh()
            }
          }
        })
      ).labelsHidden().toggleStyle(.switch).controlSize(.small)
    }
  }
}
