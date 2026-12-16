// Watches the Claude desktop app's sound and microphone, and pauses or lowers Spotify while Claude
// talks or listens. Event driven: Core Audio tells us when something changes. The only timer is the
// sound-level check, and it runs only while Claude has its sound output open.
import AppKit
import CoreAudio
import Foundation

let watchedPrefixes = ["com.anthropic.claudefordesktop"]
let ownBundleID = "work.mates.claudeduck"
let spotifyID = "com.spotify.client"
let restoreDelay = 1.2   // seconds of quiet before Spotify comes back

let supportDir: URL = {
  let u = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ClaudeDuck")
  try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
  return u
}()
let logURL = supportDir.appendingPathComponent("duck.log")

func log(_ s: String) {
  let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
  if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
  else { try? line.write(to: logURL, atomically: true, encoding: .utf8) }
}

func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
  AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}
func bundleID(_ id: AudioObjectID) -> String {
  var a = addr(kAudioProcessPropertyBundleID); var s: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<CFString?>.size)
  guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr, let v = s?.takeRetainedValue() else { return "" }
  return v as String
}
func flag(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Bool {
  var a = addr(sel); var v: UInt32 = 0; var size = UInt32(4)
  return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr && v != 0
}
func isPlaying(_ id: AudioObjectID) -> Bool { flag(id, kAudioProcessPropertyIsRunningOutput) }
func usingMic(_ id: AudioObjectID) -> Bool { flag(id, kAudioProcessPropertyIsRunningInput) }
func objectList(_ sel: AudioObjectPropertySelector) -> [AudioObjectID] {
  let sys = AudioObjectID(kAudioObjectSystemObject); var a = addr(sel); var size: UInt32 = 0
  guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr else { return [] }
  var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
  AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids); return ids
}

// MARK: Spotify (never launches it: acts only when it is already running)

enum Spotify {
  static var running: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: spotifyID).isEmpty }
  @discardableResult static func run(_ cmd: String) -> NSAppleEventDescriptor? {
    var err: NSDictionary?
    let r = NSAppleScript(source: "tell application id \"\(spotifyID)\" to \(cmd)")?.executeAndReturnError(&err)
    if let err { log("spotify: \(err[NSAppleScript.errorMessage] ?? err)") }
    return r
  }
  static var state: String? { run("get player state as string")?.stringValue }
  static var volume: Int? { run("get sound volume").map { Int($0.int32Value) } }
  static func setVolume(_ v: Int) { run("set sound volume to \(v)") }
}

enum DuckMode: String { case pause, lower }

final class Ducker {
  /// How loud Spotify stays while Claude talks, in percent of its own volume (100 = unchanged).
  static let levels = Array(stride(from: 10, through: 100, by: 10))
  var level: Int {
    get { let v = UserDefaults.standard.integer(forKey: "level"); return Ducker.levels.contains(v) ? v : 20 }
    set { restore(); UserDefaults.standard.set(newValue, forKey: "level") }
  }

  var mode: DuckMode {
    get { DuckMode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .pause }
    set { restore(); UserDefaults.standard.set(newValue.rawValue, forKey: "mode") }
  }
  var enabled: Bool {
    get { UserDefaults.standard.object(forKey: "enabled") as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: "enabled"); if !newValue { restore() } else { evaluate() } }
  }
  /// Called on every change of "ducking", for the menu bar icon.
  var onChange: (Bool) -> Void = { _ in }
  var isDucking: Bool { action != nil }

  private enum Action { case paused, lowered(from: Int, to: Int) }
  private var action: Action? { didSet { if (oldValue == nil) != (action == nil) { onChange(action != nil) } } }
  private var watched = Set<AudioObjectID>()
  private var seen = Set<AudioObjectID>()
  private var inputDevicesSeen = Set<AudioObjectID>()
  private var pendingRestore: DispatchWorkItem?
  private let tap = LevelTap()
  private var tapTimer: DispatchSourceTimer?
  private var micEpisode = false
  // Spotify rounds: setting 87 reads back 86. Remember both so the volume does not drift down.
  private var lastIntended: Int?, lastReadBack: Int?

  func start() {
    if let sz = (try? FileManager.default.attributesOfItem(atPath: logURL.path))?[.size] as? Int, sz > 1_000_000 {
      try? FileManager.default.removeItem(at: logURL)
    }
    let sys = AudioObjectID(kAudioObjectSystemObject)
    var procs = addr(kAudioHardwarePropertyProcessObjectList)
    AudioObjectAddPropertyListenerBlock(sys, &procs, .main) { [weak self] _, _ in self?.attachProcesses(); self?.evaluate() }
    var devs = addr(kAudioHardwarePropertyDevices)
    AudioObjectAddPropertyListenerBlock(sys, &devs, .main) { [weak self] _, _ in self?.attachInputDevices() }
    attachInputDevices(); attachProcesses()
    log("started \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "dev"), mode \(mode.rawValue), watching \(watched.count) Claude audio processes")
    evaluate()
  }

  // Process events: macOS sends none for "is running output" itself (checked on macOS 26), but it does
  // for "is running" and "devices". On either, read the state again.
  private func attachProcesses() {
    let current = Set(objectList(kAudioHardwarePropertyProcessObjectList))
    watched.formIntersection(current); seen.formIntersection(current)
    for id in current where !seen.contains(id) {
      seen.insert(id)
      let bid = bundleID(id)
      guard watchedPrefixes.contains(where: { bid.hasPrefix($0) }) else { continue }
      watched.insert(id)
      for sel in [kAudioProcessPropertyIsRunning, kAudioProcessPropertyDevices] {
        var a = addr(sel)
        AudioObjectAddPropertyListenerBlock(id, &a, .main) { [weak self] _, _ in self?.evaluate() }
      }
    }
  }

  // Microphone events: process events miss when the mic starts, but input devices report when they run.
  private func attachInputDevices() {
    for d in objectList(kAudioHardwarePropertyDevices) where !inputDevicesSeen.contains(d) {
      var sa = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
      var ss: UInt32 = 0
      guard AudioObjectGetPropertyDataSize(d, &sa, 0, nil, &ss) == noErr, ss > 0 else { continue }
      inputDevicesSeen.insert(d)
      var ra = addr(kAudioDevicePropertyDeviceIsRunningSomewhere)
      AudioObjectAddPropertyListenerBlock(d, &ra, .main) { [weak self] _, _ in self?.evaluate() }
    }
  }

  // Claude keeps its output open and silent for about 30 s after a reading or dictation, and the
  // headphones reconfigure when the mic opens or closes. So: talking = mic on, or the tap hears sound.
  private func manageTap() {
    let outOpen = watched.contains(where: isPlaying)
    if outOpen && enabled {
      if !tap.active || tap.processes != watched {
        tap.start(watched)
        if tap.active && tapTimer == nil {
          let t = DispatchSource.makeTimerSource(queue: .main)
          t.schedule(deadline: .now() + 0.25, repeating: 0.25)
          t.setEventHandler { [weak self] in self?.evaluate() }
          t.resume(); tapTimer = t
        }
      }
    } else if tap.active {
      tap.stop(); tapTimer?.cancel(); tapTimer = nil
    }
  }
  private func claudeTalking() -> Bool {
    let mic = watched.contains(where: usingMic)
    let out = watched.contains(where: isPlaying)
    if mic { micEpisode = true } else if !out { micEpisode = false }
    if tap.active { return mic || tap.secondsSinceLoud() < 0.5 }
    return mic || (out && !micEpisode)   // no tap (no permission): fall back to "output open"
  }

  func evaluate() {
    manageTap()
    guard enabled else { return }
    if claudeTalking() { duck() }
    else if action != nil && pendingRestore == nil {
      let w = DispatchWorkItem { [weak self] in
        guard let self else { return }
        self.pendingRestore = nil
        if !self.claudeTalking() { self.restore() }
      }
      pendingRestore = w; DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay, execute: w)
    }
  }

  private func duck() {
    pendingRestore?.cancel(); pendingRestore = nil
    guard action == nil, Spotify.running else { return }
    switch mode {
    case .pause:
      guard Spotify.state == "playing" else { return }
      Spotify.run("pause"); action = .paused; log("pause Spotify")
    case .lower:
      guard let v = Spotify.volume else { return }
      let original = (v == lastReadBack ? lastIntended : nil) ?? v
      let target = Int((Double(original) * Double(level) / 100).rounded())
      guard target < v else { return }   // 100 %: leave it as it is
      Spotify.setVolume(target); action = .lowered(from: original, to: target); log("lower Spotify \(v) -> \(target) (\(level) %)")
    }
  }

  /// Puts Spotify back as it was, unless the person changed it by hand meanwhile.
  func restore() {
    pendingRestore?.cancel(); pendingRestore = nil
    guard let a = action else { return }
    action = nil
    guard Spotify.running else { return }
    switch a {
    case .paused:
      guard Spotify.state == "paused" else { log("resume skipped: Spotify changed by hand"); return }
      Spotify.run("play"); log("resume Spotify")
    case .lowered(let original, let target):
      guard let cur = Spotify.volume, abs(cur - target) <= 2 else { log("restore skipped: volume changed by hand"); return }
      Spotify.setVolume(original); lastIntended = original; lastReadBack = Spotify.volume
      log("restore Spotify volume \(cur) -> \(original)")
    }
  }
}
