// Measures whether the Claude app is actually making sound (not just holding a silent output open).
// Uses a Core Audio process tap (macOS 14.2+). Needs the "system audio recording" permission.
import CoreAudio
import Foundation
import os

func defaultOutputUID() -> String? {
  var a = addr(kAudioHardwarePropertyDefaultSystemOutputDevice); var dev = AudioObjectID(0); var size = UInt32(4)
  guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &dev) == noErr else { return nil }
  var u = addr(kAudioDevicePropertyDeviceUID); var s: Unmanaged<CFString>?; var sz = UInt32(MemoryLayout<CFString?>.size)
  guard AudioObjectGetPropertyData(dev, &u, 0, nil, &sz, &s) == noErr, let v = s?.takeRetainedValue() else { return nil }
  return v as String
}

let loudThreshold: Float = 0.003

final class LevelTap {
  private let unknown = AudioObjectID(kAudioObjectUnknown)
  private var tapID = AudioObjectID(kAudioObjectUnknown)
  private var aggID = AudioObjectID(kAudioObjectUnknown)
  private var procID: AudioDeviceIOProcID?
  private let lastLoud = OSAllocatedUnfairLock(initialState: 0.0)
  let maxPeak = OSAllocatedUnfairLock(initialState: Float(0))
  private(set) var processes: Set<AudioObjectID> = []
  var active: Bool { procID != nil }

  func secondsSinceLoud() -> Double { CFAbsoluteTimeGetCurrent() - lastLoud.withLock { $0 } }

  @discardableResult func start(_ procs: Set<AudioObjectID>) -> Bool {
    stop()
    let d = CATapDescription(stereoMixdownOfProcesses: Array(procs))
    d.uuid = UUID(); d.isPrivate = true; d.name = "Claude Duck"
    var err = AudioHardwareCreateProcessTap(d, &tapID)
    guard err == noErr else { log("tap: create failed \(err)"); tapID = unknown; return false }
    let dict: [String: Any] = [
      kAudioAggregateDeviceNameKey: "Claude Duck tap",
      kAudioAggregateDeviceUIDKey: UUID().uuidString,
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceIsStackedKey: false,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: d.uuid.uuidString]],
    ]
    // No real device in the aggregate: adding the Bluetooth headphones made them switch to
    // their low-quality "call" mode (tinny sound). The tap alone is enough to read the level.
    err = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggID)
    guard err == noErr else { log("tap: aggregate failed \(err)"); aggID = unknown; stop(); return false }
    let lock = lastLoud, mp = maxPeak
    err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { _, inData, _, _, _ in
      var peak: Float = 0
      for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData)) {
        guard let p = b.mData else { continue }
        let f = p.assumingMemoryBound(to: Float.self)
        for i in 0..<(Int(b.mDataByteSize) / 4) { let v = abs(f[i]); if v > peak { peak = v } }
      }
      let pk = peak; mp.withLock { $0 = max($0, pk) }
      if pk > loudThreshold { let t = CFAbsoluteTimeGetCurrent(); lock.withLock { $0 = t } }
    }
    guard err == noErr, let procID else { log("tap: ioproc failed \(err)"); stop(); return false }
    err = AudioDeviceStart(aggID, procID)
    guard err == noErr else { log("tap: start failed \(err)"); stop(); return false }
    processes = procs
    return true
  }

  func stop() {
    if let p = procID { AudioDeviceStop(aggID, p); AudioDeviceDestroyIOProcID(aggID, p); procID = nil }
    if aggID != unknown { AudioHardwareDestroyAggregateDevice(aggID); aggID = unknown }
    if tapID != unknown { AudioHardwareDestroyProcessTap(tapID); tapID = unknown }
    processes = []
  }
}
