import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Public Entry Point

public final class NotchCeremony {
  public static let shared = NotchCeremony()

  private let state = CeremonyState()
  private var panel: CeremonyPanel?
  private var host: NSHostingView<NotchCeremonyRootView>?
  private var dismissWorkItem: DispatchWorkItem?
  private var presentationToken: UInt64 = 0
  private var targetDisplayID: CGDirectDisplayID?
  private var observersInstalled = false

  private init() {}

  public func present(
    kind: String,
    screen: NSScreen? = nil,
    title: String = "",
    detail: String = "",
    provider: String = "Codex",
    count: Int = 1,
    expiry: Date? = nil
  ) {
    let work: () -> Void = { [weak self] in
      guard let self else { return }
      self.presentOnMain(
        kind: kind,
        screen: screen,
        title: title,
        detail: detail,
        provider: provider,
        count: count,
        expiry: expiry
      )
    }
    if Thread.isMainThread {
      work()
    } else {
      DispatchQueue.main.async(execute: work)
    }
  }

  public func dismiss() {
    let work: () -> Void = { [weak self] in
      guard let self else { return }
      self.dismissOnMain()
    }
    if Thread.isMainThread {
      work()
    } else {
      DispatchQueue.main.async(execute: work)
    }
  }

  // MARK: - Main-Thread Coordination

  private func presentOnMain(
    kind: String,
    screen: NSScreen?,
    title: String,
    detail: String,
    provider: String,
    count: Int,
    expiry: Date?
  ) {
    installObserversIfNeeded()
    dismissWorkItem?.cancel()
    dismissWorkItem = nil
    presentationToken &+= 1
    let token = presentationToken

    let resolvedScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
    targetDisplayID = resolvedScreen.flatMap(Self.displayID(for:))

    let metrics = CeremonyScreenMetrics.resolve(for: resolvedScreen)
    let resolvedKind = CeremonyKind.parse(kind)
    let sanitizedProvider = CeremonyText.sanitizeProvider(provider)
    let sanitizedTitle = CeremonyText.sanitizeText(title)
    let sanitizedDetail = CeremonyText.sanitizeText(detail)
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || flag("quiet")

    let payload = CeremonyPayload(
      id: UUID(),
      kind: resolvedKind,
      title: sanitizedTitle,
      detail: sanitizedDetail,
      provider: sanitizedProvider,
      count: max(1, count),
      expiry: expiry,
      startedAt: Date(),
      metrics: metrics,
      reduceMotion: reduceMotion
    )

    ensurePanel()
    panel?.orderOut(nil)
    state.payload = payload
    positionPanel(on: resolvedScreen, compact: !resolvedKind.usesFlipCard)
    host?.layoutSubtreeIfNeeded()

    if let panel {
      panel.setAccessibilityTitle(payload.accessibilitySummary)
      panel.displayIfNeeded()
      panel.orderFrontRegardless()
    }

    if NSWorkspace.shared.isVoiceOverEnabled {
      NSAccessibility.post(
        element: NSApp as Any,
        notification: .announcementRequested,
        userInfo: [
          .announcement: payload.accessibilitySummary,
          .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ]
      )
    }

    let item = DispatchWorkItem { [weak self] in
      guard let self, self.presentationToken == token else { return }
      self.dismissOnMain()
    }
    dismissWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + payload.totalDuration + 0.08, execute: item)
  }

  private func dismissOnMain() {
    dismissWorkItem?.cancel()
    dismissWorkItem = nil
    presentationToken &+= 1
    panel?.orderOut(nil)
    state.payload = nil
    // A hidden full-size ceremony window and its render tree need not remain
    // allocated between reminders. Presentation lazily recreates them.
    panel?.contentView = nil
    panel?.close()
    host = nil
    panel = nil
    targetDisplayID = nil
  }

  private func ensurePanel() {
    if panel != nil { return }
    let created = CeremonyPanel(
      contentRect: NSRect(x: 0, y: 0, width: 680, height: 100),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    created.isOpaque = false
    created.backgroundColor = .clear
    created.hasShadow = false
    created.hidesOnDeactivate = false
    created.ignoresMouseEvents = true
    created.isMovable = false
    created.isReleasedWhenClosed = false
    created.animationBehavior = .none
    created.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
    created.collectionBehavior = [
      .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary,
    ]
    created.setAccessibilityRole(.popover)

    let hostingView = NSHostingView(rootView: NotchCeremonyRootView(state: state))
    hostingView.sizingOptions = []
    hostingView.safeAreaRegions = []
    created.contentView = hostingView

    panel = created
    host = hostingView
  }

  private func positionPanel(on screen: NSScreen?, compact: Bool) {
    guard let panel, let target = screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
    let metrics = CeremonyScreenMetrics.resolve(for: target)
    let frame = Self.overlayFrame(on: target.frame, stripHeight: metrics.notchHeight, compact: compact)
    panel.setFrame(frame, display: true)
  }

  /// Same screen-top origin as the compact programming strip. The window
  /// remains nonactivating and mouse-transparent, including its glow canvas.
  static func overlayFrame(on screen: CGRect, stripHeight: CGFloat, compact: Bool) -> CGRect {
    let width = min(CGFloat(680), screen.width)
    let desiredHeight: CGFloat = compact ? max(100, stripHeight + 66) : 580
    let height = max(0, min(desiredHeight, screen.height))
    return NSRect(x: round(screen.midX - width / 2), y: screen.maxY - height,
      width: width, height: height)
  }

  #if ISLAND_TEST
  /// Construct exactly the production panel without ordering it onto any
  /// screen, playing sound, posting an announcement, or firing a reminder.
  @MainActor static func verifiesMouseTransparentPanel() -> Bool {
    let instance = NotchCeremony()
    instance.ensurePanel()
    guard let panel = instance.panel else { return false }
    let valid = !panel.isVisible && !panel.canBecomeKey && !panel.canBecomeMain
      && panel.ignoresMouseEvents && panel.styleMask.contains(.nonactivatingPanel)
      && !panel.isOpaque && panel.level.rawValue > NSWindow.Level.statusBar.rawValue
    instance.dismissOnMain()
    return valid
  }
  #endif

  private func installObserversIfNeeded() {
    guard !observersInstalled else { return }
    observersInstalled = true

    NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.handleScreenOrAccessibilityChange()
    }

    NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.handleScreenOrAccessibilityChange()
    }
  }

  private func handleScreenOrAccessibilityChange() {
    guard var current = state.payload else { return }
    let resolvedScreen = resolveTrackedScreen()
    positionPanel(on: resolvedScreen, compact: !current.kind.usesFlipCard)
    current.metrics = CeremonyScreenMetrics.resolve(for: resolvedScreen)
    current.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || flag("quiet")
    state.payload = current
  }

  private func resolveTrackedScreen() -> NSScreen? {
    if let targetDisplayID {
      if let matched = NSScreen.screens.first(where: { Self.displayID(for: $0) == targetDisplayID })
      {
        return matched
      }
    }
    return NSScreen.main ?? NSScreen.screens.first
  }

  private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
    guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    else { return nil }
    return CGDirectDisplayID(number.uint32Value)
  }
}

// MARK: - Non-Activating Panel

private final class CeremonyPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}
