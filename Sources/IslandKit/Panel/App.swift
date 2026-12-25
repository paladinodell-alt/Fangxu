import AppKit
import SwiftUI
import UserNotifications

public enum IslandNotificationRoute: Equatable, Sendable {
  case ignoreLocked
  case usage
  case ignoreSession
  case moreOverview
  case preserveDraft
}

public enum IslandNotificationRouter {
  public static let defaultIsAppHost = true

  public static let alertIdentifierPrefix = "island-alert-"
  public static let recoveryIdentifierPrefix = "island-recovery-"
  public static func parseAlertKind(from identifier: String) -> IslandAlertKind? {
    let prefix: String
    if identifier.hasPrefix(alertIdentifierPrefix) { prefix = alertIdentifierPrefix }
    else if identifier.hasPrefix(recoveryIdentifierPrefix) { prefix = recoveryIdentifierPrefix }
    else { return nil }
    let suffix = identifier.dropFirst(prefix.count)
    let rawKind = suffix.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
    return IslandAlertKind(rawValue: rawKind)
  }

  public static func alertDestination(for kind: IslandAlertKind) -> IslandNotificationRoute {
    switch kind {
    case .systemTemperature, .systemMemory, .systemFan, .systemHealth, .systemBattery,
      .systemDisconnected:
      return .moreOverview
    }
  }

  public static func hasActiveDraft(
    expanded: Bool,
    isTypingText: Bool,
    editingNoteID: String?,
    newNoteDraft: String,
    editingNoteDraft: String,
    notesModuleActive: Bool = false
  ) -> Bool {
    guard expanded else { return false }
    if isTypingText { return true }
    guard notesModuleActive else { return false }
    return editingNoteID != nil
      || !newNoteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !editingNoteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  public static func resolve(
    identifier: String,
    screenLocked: Bool = false,
    isAppHost: Bool = IslandNotificationRouter.defaultIsAppHost,
    hasActiveDraft: Bool = false
  ) -> IslandNotificationRoute {
    if screenLocked { return .ignoreLocked }
    if identifier == "usage" || identifier.hasPrefix("usage.") {
      if hasActiveDraft { return .preserveDraft }
      return .usage
    }
    if isAppHost {
      if identifier.hasPrefix("island-power-") {
        if hasActiveDraft { return .preserveDraft }
          return identifier.hasPrefix("island-power-mac-") ? .moreOverview : .ignoreSession
      }
      if identifier.hasPrefix(alertIdentifierPrefix) || identifier.hasPrefix(recoveryIdentifierPrefix) {
        if hasActiveDraft { return .preserveDraft }
          if let kind = parseAlertKind(from: identifier) {
          return alertDestination(for: kind)
        }
        return .moreOverview
      }
    }
    return .ignoreSession
  }
}

/// AppKit dispatches Command editing shortcuts through the application's
/// Edit menu even for utility/nonactivating panels. Keep a native menu rather
/// than intercepting keyboard events or implementing clipboard operations.
final class NativeTextEditMenu: NSObject, NSMenuItemValidation {
  static let shared = NativeTextEditMenu()

  private var focusedText: NSTextView? {
    NSApp.keyWindow?.firstResponder as? NSTextView
  }

  func install() {
    let bar = NSApp.mainMenu ?? NSMenu()
    if bar.items.isEmpty {
      // AppKit reserves the first item for the application menu.
      let application = NSMenuItem(title: ProductPresentation.displayName, action: nil, keyEquivalent: "")
      application.submenu = NSMenu(title: ProductPresentation.displayName)
      bar.addItem(application)
    }
    if bar.items.contains(where: { $0.identifier?.rawValue == "fangxu.text.edit" }) { return }
    let parent = NSMenuItem(title: tr("编辑"), action: nil, keyEquivalent: "")
    parent.identifier = NSUserInterfaceItemIdentifier("fangxu.text.edit")
    let edit = NSMenu(title: tr("编辑"))
    parent.submenu = edit
    func add(_ title: String, _ action: Selector, _ key: String, redo: Bool = false) {
      let item = NSMenuItem(title: tr(title), action: action, keyEquivalent: key)
      item.target = self
      item.keyEquivalentModifierMask = redo ? [.command, .shift] : .command
      edit.addItem(item)
    }
    add("撤销", #selector(undo(_:)), "z")
    add("重做", #selector(redo(_:)), "Z", redo: true)
    edit.addItem(.separator())
    add("剪切", #selector(cut(_:)), "x")
    add("复制", #selector(copy(_:)), "c")
    add("粘贴", #selector(paste(_:)), "v")
    edit.addItem(.separator())
    add("全选", #selector(selectAll(_:)), "a")
    bar.addItem(parent)
    NSApp.mainMenu = bar
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    guard let text = focusedText, let action = item.action else { return false }
    if action == #selector(undo(_:)) { return text.isEditable && text.undoManager?.canUndo == true }
    if action == #selector(redo(_:)) { return text.isEditable && text.undoManager?.canRedo == true }
    guard text.responds(to: action), text.isSelectable else { return false }
    if action == #selector(cut(_:)) || action == #selector(paste(_:)) {
      guard text.isEditable else { return false }
    }
    // Honor native text editor validation, including secure text fields.
    return text.validateUserInterfaceItem(item)
  }

  private func forward(_ action: Selector, _ sender: Any?) {
    guard let text = focusedText, text.isSelectable, text.responds(to: action) else { return }
    if action == #selector(cut(_:)) || action == #selector(paste(_:)) {
      guard text.isEditable else { return }
    }
    // Check again at dispatch time; a previously validated item must not edit
    // a different window after focus has moved. No clipboard API is used here.
    let probe = NSMenuItem(title: "", action: action, keyEquivalent: "")
    guard validateMenuItem(probe), focusedText === text else { return }
    _ = NSApp.sendAction(action, to: text, from: sender)
  }
  @objc private func selectAll(_ sender: Any?) { forward(#selector(selectAll(_:)), sender) }
  @objc private func copy(_ sender: Any?) { forward(#selector(copy(_:)), sender) }
  @objc private func cut(_ sender: Any?) { forward(#selector(cut(_:)), sender) }
  @objc private func paste(_ sender: Any?) { forward(#selector(paste(_:)), sender) }
  @objc private func undo(_ sender: Any?) {
    guard let text = focusedText, text.isEditable, text.undoManager?.canUndo == true else { return }
    text.undoManager?.undo()
  }
  @objc private func redo(_ sender: Any?) {
    guard let text = focusedText, text.isEditable, text.undoManager?.canRedo == true else { return }
    text.undoManager?.redo()
  }
}
final class IslandPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
  let s = Store()
  let panel = IslandPanel(
    contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
    defer: false)
  var guide: NSWindow?
  var glanceImages = [String: NSImage]()
  var glanceReadings = [String: MenuReading]()
  var usageIcons = [String: NSStatusItem]()
  var settings: NSWindow?
  var hoverJob: DispatchWorkItem?
  var entered = false, locked = false
  var previous: NSRunningApplication?
  var bypassHover = false
  var monitor: Any?
  var timer: Timer?
  private var screenLayoutJob: DispatchWorkItem?
  // Last ordinary strip frame only if it really was visible when a reminder
  // began. This is not the reminder's large, mouse-transparent glow window.
  private var ceremonyHoverFrame: NSRect?
  var previewOnly = false
  var selectedScreen: NSScreen? {
    if str("screen") == "跟随焦点" {
      if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
          as? [[String: Any]],
        let f = list.first(where: {
          ($0["kCGWindowOwnerPID"] as? Int32) == pid && ($0["kCGWindowLayer"] as? Int) == 0
        }), let bounds = f["kCGWindowBounds"] as? [String: Double], let x = bounds["X"],
        let y = bounds["Y"], let w = bounds["Width"], let h = bounds["Height"],
        let maxY = NSScreen.screens.first?.frame.maxY,
        let match = NSScreen.screens.first(where: {
          $0.frame.contains(CGPoint(x: x + w / 2, y: maxY - y - h / 2))
        })
      {
        return match
      }

      return NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        ?? NSScreen.screens.first
    }
    return NSScreen.screens.first { $0.localizedName == str("screen") } ?? NSScreen.screens.first
  }
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler complete: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    complete(s.mutedScene ? [] : [.banner])
  }
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler complete: @escaping () -> Void
  ) {
    let key = response.notification.request.identifier
    guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else {
      complete()
      return
    }
    DispatchQueue.main.async { [self] in
      defer { complete() }
      let hasActiveDraft = IslandNotificationRouter.hasActiveDraft(
        expanded: s.expanded,
        isTypingText: panel.firstResponder is NSTextView,
        editingNoteID: IslandDeck.shared.hasUnsavedNoteDraft ? "quick-note-draft" : IslandDeck.shared.editingNoteID,
        newNoteDraft: IslandDeck.shared.newNoteDraft,
        editingNoteDraft: IslandDeck.shared.editingNoteDraft,
        notesModuleActive: UnifiedIslandModule.resolve(num(UnifiedIslandModule.preferenceKey)) == .notes
      )
      let route = IslandNotificationRouter.resolve(
        identifier: key,
        screenLocked: s.screenLocked,
        hasActiveDraft: hasActiveDraft
      )
      applyNotificationRoute(route)
    }
  }
  private func applyNotificationRoute(_ route: IslandNotificationRoute) {
    switch route {
    case .ignoreLocked, .preserveDraft, .ignoreSession:
      return
    case .usage:
      showUsage()
    case .moreOverview:
      prefs.set(UnifiedIslandModule.system.rawValue, forKey: UnifiedIslandModule.preferenceKey)
      show(preserveRoute: true)
      panel.makeKey()
    }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    NativeTextEditMenu.shared.install()
    if !previewOnly, Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.hidesOnDeactivate = false
    panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    panel.collectionBehavior = [
      .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary,
    ]
    panel.isReleasedWhenClosed = false
    panel.animationBehavior = .none
    let panelHost = IslandPanelHostingView(rootView: IslandView(s: s))
    panelHost.sizingOptions = []
    panelHost.safeAreaRegions = []
    panel.contentView = panelHost
    panel.setAccessibilityTitle(ProductPresentation.displayName)
    s.onShow = { [weak self] in
      guard let self else { return }
      self.show()
      if !self.locked { self.panel.makeKey() }
    }
    s.onHide = { [weak self] in self?.collapse() }
    s.onGuide = { [weak self] in
      guard let self else { return }
      CeremonyCoordinator.shared.cancelActive(restoreIsland: false)
      if self.s.expanded { self.collapse() }
      self.showGuide()
    }
    s.onSettings = { [weak self] in self?.showSettings() }
    s.onSettingsTab = { [weak self] tab in self?.showSettingsTab(tab) }
    s.onUpdate = { [weak self] in
      guard let self else { return }
      if self.s.items.contains(where: { CompactPresentation.currentPending($0, now: Date()) }) {
        CeremonyCoordinator.shared.cancelActive(restoreIsland: false, holdPersistentDanger: true)
      }
      self.layout()
    }
    CeremonyCoordinator.shared.screenProvider = { [weak self] in self?.selectedScreen }
    CeremonyCoordinator.shared.isLocked = { [weak self] in self?.locked ?? false }
    CeremonyCoordinator.shared.isBusyOrInterruptible = { [weak self] in
      self?.isCeremonyBlocked ?? false
    }
    CeremonyCoordinator.shared.isQuietSuppressed = { [weak self] in
      self?.s.mutedScene ?? false
    }
    // Screen-top reminder temporarily replaces only the collapsed strip.
    // Keep updating the Store underneath; restoring never replays stale UI.
    CeremonyCoordinator.shared.onHideIsland = { [weak self] in
      guard let self, CeremonyCoordinator.coversCollapsedStrip(
        presenting: CeremonyCoordinator.shared.isPresenting, expanded: self.s.expanded, blocked: self.isCeremonyBlocked
      ) else { return }
      if self.panel.isVisible { self.ceremonyHoverFrame = self.panel.frame }
      self.panel.orderOut(nil)
    }
    CeremonyCoordinator.shared.onRestoreIsland = { [weak self] in
      self?.layout()
    }
    IslandAlertCenter.shared.isBannerQuietSuppressed = { [weak self] in
      self?.s.mutedScene ?? true
    }
    IslandAlertCenter.shared.onActiveAlertsChanged = { active in
      CeremonyCoordinator.shared.reconcileSystem(active)
    }
    IslandAlertCenter.shared.onCeremonyAlert = { alert in
      CeremonyCoordinator.shared.enqueueSystemAlert(alert)
    }
    IslandAlertCenter.shared.onCeremonyRecovery = { recovery in
      CeremonyCoordinator.shared.enqueueSystemRecovery(recovery)
    }
    IslandAlertCenter.shared.onPowerNotice = { notice in
      CeremonyCoordinator.shared.enqueuePowerNotice(notice)
    }
    s.settingsChanged = { [weak self] in
      guard let self else { return }
      // A scheduled transition must never outlive its interaction settings.
      self.hoverJob?.cancel()
      self.hoverJob = nil
      self.s.merge()
      self.layout()
    }
    let nc = NotificationCenter.default
    nc.addObserver(
      self, selector: #selector(screenChanged),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(screenChanged), name: NSWorkspace.activeSpaceDidChangeNotification,
      object: nil)
    let workspace = NSWorkspace.shared.notificationCenter
    workspace.addObserver(self, selector:#selector(sleepDisplays), name:NSWorkspace.screensDidSleepNotification, object:nil)
    workspace.addObserver(self, selector:#selector(wakeDisplays), name:NSWorkspace.screensDidWakeNotification, object:nil)
    let dc = DistributedNotificationCenter.default()
    dc.addObserver(
      self, selector: #selector(lock), name: NSNotification.Name("com.apple.screenIsLocked"),
      object: nil)
    dc.addObserver(
      self, selector: #selector(unlock), name: NSNotification.Name("com.apple.screenIsUnlocked"),
      object: nil)
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
      self?.key(e) == true ? nil : e
    }
    timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
      self?.tick()
    }
    timer?.tolerance = 0.025
    if !previewOnly { s.start() }
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(screenChanged),
      name: NSWorkspace.didActivateApplicationNotification, object: nil)
    layout()

    if previewOnly {
      s.pinned = true
      show()
      return
    }
    if args.contains("--guide")
      || (!flag("guideFinished") && !args.contains("--settings") && !args.contains("--panel"))
    {
      showGuide()
    }
    if args.contains("--settings") { showSettings() }
    if args.contains("--guide") { guide?.makeKeyAndOrderFront(nil) }
    if args.contains("--panel") {
      s.pinned = true
      show()
    }
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    showSettings()
    return true
  }
  func applicationWillTerminate(_ notification: Notification) {
    s.stopPolling()
    timer?.invalidate(); timer = nil
    hoverJob?.cancel(); hoverJob = nil
    screenLayoutJob?.cancel(); screenLayoutJob = nil
    if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    NotificationCenter.default.removeObserver(self)
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    DistributedNotificationCenter.default().removeObserver(self)
    IslandAlertCenter.shared.isBannerQuietSuppressed = { true }
    IslandAlertCenter.shared.onActiveAlertsChanged = nil
    IslandAlertCenter.shared.onCeremonyAlert = nil
    IslandAlertCenter.shared.onCeremonyRecovery = nil
    IslandAlertCenter.shared.onPowerNotice = nil
    CeremonyCoordinator.shared.cancelActive(clearQueue: true, restoreIsland: false)
    if s.live { unlink(socketName) }
  }
  @objc func screenChanged() {
    screenLayoutJob?.cancel()
    let job = DispatchWorkItem { [weak self] in
      self?.screenLayoutJob = nil
      self?.layout()
    }
    screenLayoutJob = job
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: job)
  }
  private var sessionLocked = (CGSessionCopyCurrentDictionary() as? [String:Any])?["CGSSessionScreenIsLocked"] as? Bool == true, displaysSleeping = false
  @objc func sleepDisplays() { displaysSleeping = true; syncLock() }
  @objc func wakeDisplays() { displaysSleeping = false; syncLock() }
  @objc func lock() { sessionLocked = true; syncLock() }
  @objc func unlock() { sessionLocked = false; syncLock() }
  private var isGuideVisible: Bool {
    guide?.isVisible == true
  }
  private var hasPendingApproval: Bool {
    s.items.contains(where: { CompactPresentation.currentPending($0, now: Date()) })
  }
  private var isCeremonyBlocked: Bool {
    if isGuideVisible { return true }
    if s.expanded { return true }
    if hasPendingApproval { return true }
    if panel.firstResponder is NSTextView { return true }
    if IslandNotificationRouter.hasActiveDraft(
      expanded: s.expanded,
      isTypingText: panel.firstResponder is NSTextView,
      editingNoteID: IslandDeck.shared.hasUnsavedNoteDraft ? "quick-note-draft" : IslandDeck.shared.editingNoteID,
      newNoteDraft: IslandDeck.shared.newNoteDraft,
      editingNoteDraft: IslandDeck.shared.editingNoteDraft,
        notesModuleActive: UnifiedIslandModule.resolve(num(UnifiedIslandModule.preferenceKey)) == .notes
    ) {
      return true
    }
    return false
  }
  private func syncLock() {
    let blocked = sessionLocked || displaysSleeping
    guard locked != blocked else { return }
    locked = blocked
    timer?.fireDate = blocked ? .distantFuture : Date()
    s.screenLocked = blocked
    if blocked {
      CeremonyCoordinator.shared.cancelActive(clearQueue: true, restoreIsland: false)
      collapse()
      panel.orderOut(nil)
    } else {
      layout()
      CeremonyCoordinator.shared.drainIfIdle()
    }
  }
  func key(_ e: NSEvent) -> Bool {
    guard panel.isKeyWindow, s.expanded, !locked else { return false }
    let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
    let text = e.charactersIgnoringModifiers?.lowercased()
    if e.keyCode == 53 {
      collapse()
      return true
    }
    if mods.contains(.command) {
      if text == "," {
        showSettings()
        return true
      }
    }
    return false
  }
  private var protectsQuickNoteDraft: Bool {
    guard s.expanded, UnifiedIslandModule.resolve(num(UnifiedIslandModule.preferenceKey)) == .notes else { return false }
    return IslandDeck.shared.hasUnsavedNoteDraft || panel.firstResponder is NSTextView
  }

  private func pointerInsidePanel() -> Bool {
    CeremonyCoordinator.pointerInsideProgrammingStrip(
      panelVisible: panel.isVisible, panelFrame: panel.frame, coveredFrame: ceremonyHoverFrame,
      presenting: CeremonyCoordinator.shared.isPresenting, expanded: s.expanded,
      hoverEnabled: flag("hover"), point: NSEvent.mouseLocation)
  }

  func tick() {
    guard !locked else { return }
    if CeremonyCoordinator.shared.isPresenting {
      if isGuideVisible {
        CeremonyCoordinator.shared.cancelActive(restoreIsland: false)
      } else if isCeremonyBlocked {
        CeremonyCoordinator.shared.cancelActive(holdPersistentDanger: true)
      }
    }
    if CeremonyCoordinator.shared.hasPendingQueue && !CeremonyCoordinator.shared.isPresenting {
      CeremonyCoordinator.shared.drainIfIdle()
    }

    let inside = pointerInsidePanel()
    // Keep interactive timing unchanged; skip unnecessary idle mouse polls.
    if !inside && !entered && !s.expanded && !isGuideVisible &&
       !CeremonyCoordinator.shared.hasPendingQueue &&
       CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved) > 5 {
      timer?.fireDate = Date(timeIntervalSinceNow: 0.2)
    }
    if inside == entered { return }
    entered = inside
    hoverJob?.cancel()
    if !inside { bypassHover = false }
    if inside {
      if bypassHover || s.expanded || !flag("hover") { return }
      if flag("smart") && NSEvent.pressedMouseButtons != 0 { return }
    } else if !s.expanded || !flag("leave") {
      return
    }
    let job = DispatchWorkItem { [weak self] in
      guard let self, self.entered == inside else { return }
      self.hoverJob = nil
      // The cursor, settings, drag state or window may have changed since the
      // previous 100ms poll, especially during a long user-selected delay.
      let stillInside = self.pointerInsidePanel()
      if inside {
        if HoverInteractionPolicy.allowsExpansion(inside: stillInside, expanded: self.s.expanded,
          bypass: self.bypassHover, locked: self.locked || self.s.screenLocked,
          enabled: flag("hover"), suppressDragging: flag("smart"),
          pressedButtons: NSEvent.pressedMouseButtons != 0) { self.show() }
      } else if HoverInteractionPolicy.allowsCollapse(inside: stillInside, expanded: self.s.expanded,
        locked: self.locked || self.s.screenLocked, enabled: flag("leave"), pinned: self.s.pinned,
        protectsDraft: self.protectsQuickNoteDraft, editingText: self.panel.firstResponder is NSTextView) {
        self.collapse()
      }
    }
    hoverJob = job
    DispatchQueue.main.asyncAfter(
      deadline: .now() + (inside ? prefs.double(forKey: "delay") : 0.26), execute: job)
  }
  func layout(animated: Bool = false) {
    guard let screen = selectedScreen, !locked else { return }
    let geometry = IslandGeometry.resolve(
      screen, verbose: flag("verbose"), usage: flag("compactUsage"),
      count: s.items.count)
    if s.geometry != geometry { s.geometry = geometry }
    let topInset = screen.safeAreaInsets.top > 0 ? screen.safeAreaInsets.top : 2
    if s.expandedTopInset != topInset { s.expandedTopInset = topInset }
    let expandedSize = ExpandedPanelSize.read(prefs)
    let effective = expandedSize.effective(on: screen.frame)
    if s.effectiveExpandedSize != effective { s.effectiveExpandedSize = effective }
    let busy = CompactPresentation.lead(in: s.items, previous: s.compactLeadKey,
      now: Date()) != nil
    updateUsageIcons()
    if CeremonyCoordinator.shared.isPresenting && isCeremonyBlocked {
      CeremonyCoordinator.shared.cancelActive(restoreIsland: false, holdPersistentDanger: !isGuideVisible)
    }
    if !CeremonyCoordinator.shared.isPresenting { ceremonyHoverFrame = nil }
    if isGuideVisible && !hasPendingApproval && (!s.expanded || !panel.isVisible) {
      ceremonyHoverFrame = nil
      if panel.isVisible { panel.orderOut(nil) }
      return
    }
    let full = screen.visibleFrame.maxY == screen.frame.maxY && screen.safeAreaInsets.top == 0
    if !s.expanded && ((flag("hideFull") && full) || (flag("idle") && !busy)) {
      ceremonyHoverFrame = nil
      panel.orderOut(nil)
      return
    }
    let rect: NSRect
    if s.expanded {
      rect = expandedSize.frame(on: screen.frame)
    } else {
      let width = min(geometry.width, max(1, screen.frame.width - 10))
      rect = NSRect(x: screen.frame.midX - width / 2 + geometry.offset,
                    y: screen.frame.maxY - geometry.height, width: width, height: geometry.height)
    }
    if panel.frame != rect {
      if animated && !flag("quiet") && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = s.expanded ? 0.2 : 0.16
          ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
          panel.animator().setFrame(rect, display: true)
        }
      } else {
        panel.setFrame(rect, display: true)
      }
    }
    // Maintain the actual current collapsed frame without revealing a second
    // bar during a reminder. The existing show()/approval paths cancel first.
    if CeremonyCoordinator.coversCollapsedStrip(
      presenting: CeremonyCoordinator.shared.isPresenting, expanded: s.expanded, blocked: false
    ) {
      if ceremonyHoverFrame != nil { ceremonyHoverFrame = rect }
      if panel.isVisible { panel.orderOut(nil) }
      return
    }
    if !panel.isVisible { panel.orderFrontRegardless() }
  }
  func show(preserveRoute: Bool = false) {
    guard !locked, !s.screenLocked else { return }
    if !preserveRoute { s.prepareExpandedRoute() }
    CeremonyCoordinator.shared.cancelActive(restoreIsland: false, holdPersistentDanger: true)
    if !s.expanded { previous = NSWorkspace.shared.frontmostApplication }
    s.expanded = true
    layout(animated: true)
  }
  @objc func collapse() {
    IslandDeck.shared.flushNoteEditor()
    hoverJob?.cancel()
    bypassHover = panel.frame.contains(NSEvent.mouseLocation)
    s.expanded = false
    s.pinned = false
    let needsRestore = panel.isKeyWindow && NSApp.isActive
    panel.resignKey()
    layout(animated: true)
    if needsRestore, let prev = previous, prev.processIdentifier != getpid() { prev.activate() }
    previous = nil
    CeremonyCoordinator.shared.drainIfIdle()
  }
  @objc func togglePanel() {
    if s.expanded {
      collapse()
    } else {
      show()
      panel.makeKey()
    }
  }
  @objc func togglePin() {
    s.pinned.toggle()
    if s.pinned { show() }
  }
  @objc func showUsage() {
    guard !locked else { return }
    prefs.set(UnifiedIslandModule.usage.rawValue, forKey: UnifiedIslandModule.preferenceKey)
    show(preserveRoute: true)
    panel.makeKey()
  }
  @objc func showSettings() {
    s.tab = activeSettingsTab(s.tab)
    if s.expanded { collapse() }
    if settings == nil {
      let win = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 800, height: 680),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered,
        defer: false)
      win.isOpaque = false
      win.backgroundColor = .clear
      win.title = ProductPresentation.displayName
      win.titleVisibility = .hidden
      win.titlebarAppearsTransparent = true
      win.toolbarStyle = .unified
      win.titlebarSeparatorStyle = .none
      let toolbar = NSToolbar(identifier:"IslandSettingsToolbar")
      toolbar.allowsUserCustomization = false
      win.toolbar = toolbar
      win.appearance = NSAppearance(named: .darkAqua)
      win.isReleasedWhenClosed = false
      win.isMovableByWindowBackground = true
      let host = NSHostingView(rootView: SettingsView(s: s))
      host.safeAreaRegions = []
      host.sizingOptions = []
      win.contentView = host
      win.contentMinSize = NSSize(width:680,height:520)
      win.setFrame(NSRect(x: 0, y: 0, width: 800, height: 680), display: false)
      win.center()
      NotificationCenter.default.addObserver(
        self, selector: #selector(settingsDidClose(_:)),
        name: NSWindow.willCloseNotification, object: win)
      settings = win
    }
    NSApp.activate(ignoringOtherApps: true)
    settings?.makeKeyAndOrderFront(nil)
  }
  func showSettingsTab(_ tab: Int) {
    s.tab = activeSettingsTab(tab)
    // Even repeated requests for the current underlying tab must leave a
    // search result or stale scroll anchor; the window may already be open.
    if settings != nil {
      NotificationCenter.default.post(name:SettingsView.explicitNavigation,object:s)
    }
    showSettings()
  }
  @objc func settingsDidClose(_ note: Notification) {
    if let win = settings {
      NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: win)
      win.contentView = nil
      settings = nil
    }
  }
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    func add(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
      let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
      i.target = self
      menu.addItem(i)
      return i
    }
    _ = add(s.expanded ? "收起面板" : "展开面板", #selector(togglePanel))
    _ = add("用量", #selector(showUsage))
    _ = add(s.pinned ? "取消固定" : "固定面板", #selector(togglePin))
    menu.addItem(.separator())
    _ = add("重播安装引导", #selector(showGuide))
    _ = add("导出诊断报告…", #selector(exportReport))
    _ = add("设置…", #selector(showSettings), ",")
    _ = add("退出 " + ProductPresentation.displayName, #selector(quit), "q")
  }
  @objc func exportReport() { LocalInfo.export(s) }
  @objc func quit() { NSApp.terminate(nil) }
}
extension App {
  func updateUsageIcons() {
    let wanted = MenuUsageVisibility.visibleAgents
    for name in Array(usageIcons.keys) where !wanted.contains(name) {
      if let item = usageIcons.removeValue(forKey: name) {
        glanceReadings[name] = nil
        NSStatusBar.system.removeStatusItem(item)
      }
    }
    for name in wanted {
      if usageIcons[name] == nil {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
          if let url = Bundle.main.url(
            forResource: name.lowercased() + "-agent-icon", withExtension: "png"),
            let image = NSImage(contentsOf: url)
          {
            image.size = NSSize(width: 15, height: 15)
            glanceImages[name] = image
          }
          button.target = self
          button.action = #selector(usageClick(_:))
          button.sendAction(on: [.leftMouseUp, .rightMouseUp])
          button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        }
        usageIcons[name] = item
      }
      guard let button = usageIcons[name]?.button else { continue }
      let reading: MenuReading
      if name == "DSH" {
        let label = s.summary(name)
        reading = MenuReading(title: label.replacingOccurrences(of: " tokens", with: ""),
                              detail: label, stacked: false)
      } else {
        let quota = MenuReading.quota(s.limitsFor(name), dates: s.resetDatesFor(name),
                                    mode: GlanceLayout.mode(name))
        if name == "Antigravity" {
          let groupLabel = s.antigravityMenuGroup?.rawValue ?? "未识别模型组"
          reading = MenuReading(title: quota.title, detail: groupLabel + " · " + quota.detail, stacked: quota.stacked)
        } else { reading = quota }
      }
      guard glanceReadings[name] != reading else { continue }
      glanceReadings[name] = reading
      let icon = glanceImages[name]
      button.title = reading.stacked ? "" : reading.title
      button.image = reading.stacked ? reading.stackedImage(icon: icon) : icon
      button.imagePosition = reading.stacked ? .imageOnly : (icon == nil ? .noImage : .imageLeading)
      button.toolTip = agentName(name) + " · " + reading.detail
      button.setAccessibilityLabel(button.toolTip)
    }
  }
  @objc func hideGlance(_ sender: NSMenuItem) {
    guard let name = sender.representedObject as? String, agents.contains(name) else { return }
    prefs.set(false, forKey: "glanceVisible." + name)
    s.objectWillChange.send()
    updateUsageIcons()
  }
  @objc func glanceSettings() {
    showSettingsTab(SettingsDestination.usage.rawValue)
  }
  @objc func usageClick(_ sender: NSStatusBarButton) {
    if NSApp.currentEvent?.type == .rightMouseUp {
      let menu = NSMenu()
      menuNeedsUpdate(menu)
      if let name = usageIcons.first(where: { $0.value.button === sender })?.key {
        let hide = NSMenuItem(title: "从菜单栏隐藏", action: #selector(hideGlance(_:)), keyEquivalent: "")
        hide.target = self
        hide.representedObject = name
        let settings = NSMenuItem(title: "菜单栏设置…", action: #selector(glanceSettings), keyEquivalent: "")
        settings.target = self
        menu.insertItem(.separator(), at: 0)
        menu.insertItem(hide, at: 0)
        menu.insertItem(settings, at: 0)
      }
      menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
    } else {
      showUsage()
    }
  }
}
