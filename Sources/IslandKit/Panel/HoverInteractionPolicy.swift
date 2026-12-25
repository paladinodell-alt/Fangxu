// Pure, execution-time checks for a delayed hover transition.
enum HoverInteractionPolicy {
  static func allowsExpansion(inside: Bool, expanded: Bool, bypass: Bool, locked: Bool,
                              enabled: Bool, suppressDragging: Bool, pressedButtons: Bool) -> Bool {
    inside && !expanded && !bypass && !locked && enabled && (!suppressDragging || !pressedButtons)
  }

  static func allowsCollapse(inside: Bool, expanded: Bool, locked: Bool, enabled: Bool,
                             pinned: Bool, protectsDraft: Bool, editingText: Bool) -> Bool {
    !inside && expanded && !locked && enabled && !pinned && !protectsDraft && !editingText
  }
}
