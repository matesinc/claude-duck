// Claude Duck: a menu bar app that pauses (or lowers) Spotify while the Claude desktop app reads a
// message aloud or listens to dictation, and puts it back when Claude is done.
import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private let ducker = Ducker()
  private var updater: Updater!
  private var statusItem: NSStatusItem!
  private let menu = NSMenu()
  private var updateLine = ""

  func applicationDidFinishLaunching(_ note: Notification) {
    // Only one copy at a time.
    let me = NSRunningApplication.current
    if NSRunningApplication.runningApplications(withBundleIdentifier: ownBundleID).contains(where: { $0 != me }) {
      NSApp.terminate(nil); return
    }

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    menu.delegate = self
    statusItem.menu = menu
    ducker.onChange = { [weak self] _ in self?.refreshIcon(); self?.updater.windowClosed() }
    refreshIcon()

    // Open at login, on by default the first time.
    if !UserDefaults.standard.bool(forKey: "loginItemSet") {
      try? SMAppService.mainApp.register()
      UserDefaults.standard.set(true, forKey: "loginItemSet")
    }

    updater = Updater(
      log: { log($0) },
      canInstall: { [weak self] in !(self?.ducker.isDucking ?? false) },
      stopCapture: { [weak self] done in self?.ducker.restore(); done() },
      resumeCapture: {})
    updater.start()
    ducker.start()
  }

  private func refreshIcon() {
    guard let button = statusItem?.button else { return }
    let name: String
    if !ducker.enabled { name = "music.note" }
    else if ducker.isDucking { name = ducker.mode == .pause ? "pause.circle.fill" : "speaker.wave.1.fill" }
    else { name = "music.note" }
    let image = NSImage(systemSymbolName: name, accessibilityDescription: "Claude Duck")
    image?.isTemplate = true
    button.image = image
    button.appearsDisabled = !ducker.enabled
    button.toolTip = "Claude Duck"
  }

  // The menu is rebuilt each time it opens, so it always shows the current state.
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    let title = NSMenuItem(title: ducker.isDucking ? "Claude is talking: Spotify on hold" : "Claude Duck", action: nil, keyEquivalent: "")
    title.isEnabled = false
    menu.addItem(title)
    menu.addItem(.separator())

    let header = NSMenuItem(title: "While Claude talks or listens", action: nil, keyEquivalent: "")
    header.isEnabled = false
    menu.addItem(header)
    menu.addItem(item("Pause Spotify", #selector(choosePause), on: ducker.mode == .pause))
    // The level is a submenu: no window to build, one click to change.
    let lower = NSMenuItem(title: "Lower Spotify to \(ducker.level) %", action: nil, keyEquivalent: "")
    lower.state = ducker.mode == .lower ? .on : .off
    let levels = NSMenu()
    for l in Ducker.levels {
      let i = item(l == 100 ? "100 % (keep it as it is)" : "\(l) %", #selector(chooseLevel(_:)), on: ducker.mode == .lower && ducker.level == l)
      i.tag = l
      levels.addItem(i)
    }
    lower.submenu = levels
    menu.addItem(lower)
    menu.addItem(.separator())

    menu.addItem(item("On", #selector(toggleEnabled), on: ducker.enabled))
    menu.addItem(item("Open at login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled))
    menu.addItem(.separator())

    let version = NSMenuItem(title: "Version \(Updater.ownVersion)\(updateLine.isEmpty ? "" : ": \(updateLine)")", action: nil, keyEquivalent: "")
    version.isEnabled = false
    menu.addItem(version)
    menu.addItem(item("Check for updates", #selector(checkUpdates), on: false))
    menu.addItem(item("Show log", #selector(showLog), on: false))
    menu.addItem(item("Quit Claude Duck", #selector(quit), on: false, key: "q"))
  }

  private func item(_ title: String, _ action: Selector, on: Bool, key: String = "") -> NSMenuItem {
    let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
    i.target = self
    i.state = on ? .on : .off
    return i
  }

  @objc private func choosePause() { ducker.mode = .pause; refreshIcon(); log("mode pause") }
  @objc private func chooseLevel(_ sender: NSMenuItem) {
    ducker.level = sender.tag; ducker.mode = .lower; refreshIcon(); log("mode lower, \(sender.tag) %")
  }
  @objc private func toggleEnabled() { ducker.enabled.toggle(); refreshIcon(); log("enabled \(ducker.enabled)") }
  @objc private func toggleLogin() {
    do {
      if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
      else { try SMAppService.mainApp.register() }
    } catch { log("login item: \(error)") }
  }
  @objc private func checkUpdates() {
    updateLine = "checking"
    updater.check(manual: true) { [weak self] outcome in
      switch outcome {
      case .upToDate: self?.updateLine = "up to date"
      case .installing(let v): self?.updateLine = "installing \(v)"
      case .readyWhenClosed(let v): self?.updateLine = "\(v) installs when Claude is quiet"
      case .cannotInstall(let r): self?.updateLine = "cannot update (\(r))"
      case .failed(let r): self?.updateLine = "update failed (\(r))"
      }
    }
  }
  @objc private func showLog() { NSWorkspace.shared.open(logURL) }
  @objc private func quit() { ducker.restore(); NSApp.terminate(nil) }

  func applicationWillTerminate(_ note: Notification) { ducker.restore() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
