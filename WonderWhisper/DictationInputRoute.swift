import Foundation
import CoreAudio
import IOKit

/// Which microphone a dictation records from. A user's explicit choice always wins. Following the
/// system default, a Bluetooth headset is passed over for a wired or built-in mic (opening a
/// headset's mic drops its audio to low-quality call mode), and a closed MacBook's built-in mic
/// (disconnected in hardware, it records silence) is never used.
enum DictationInputRoute: Equatable {
  case builtInMic
  case bluetooth
  /// Aggregate, virtual and iPhone Continuity inputs: used when chosen, never as a stand-in.
  case virtualOrContinuity
  /// USB, Thunderbolt, the headphone-jack mic and anything else.
  case other

  struct Device: Equatable {
    var uid: String
    var route: DictationInputRoute
  }

  /// The UID to record from, or nil when no input exists.
  /// - Parameters:
  ///   - priorityUIDs: the user's explicit order (empty when following the system default).
  ///   - devices: the inputs available now.
  static func resolve(
    priorityUIDs: [String],
    devices: [Device],
    systemDefaultUID: String?,
    lidClosed: Bool
  ) -> String? {
    func route(_ uid: String) -> DictationInputRoute? { devices.first { $0.uid == uid }?.route }
    func usable(_ uid: String) -> Bool {
      guard let route = route(uid) else { return false }
      return !(lidClosed && route == .builtInMic)
    }
    if let chosen = priorityUIDs.first(where: usable) { return chosen }

    guard let systemUID = systemDefaultUID, let systemRoute = route(systemUID) else {
      return systemDefaultUID
    }
    let lidMuted = lidClosed && systemRoute == .builtInMic
    guard systemRoute == .bluetooth || lidMuted else { return systemUID }

    let builtIn = lidClosed ? nil : devices.first { $0.route == .builtInMic }
    if let standIn = builtIn ?? devices.first(where: { $0.route == .other }) { return standIn.uid }
    // No wired or built-in mic: a closed lid still prefers a headset to recording silence.
    if lidMuted, let headset = devices.first(where: { $0.route == .bluetooth }) { return headset.uid }
    return systemUID
  }

  /// Classifies a Core Audio input by transport. A built-in transport is the internal mic unless
  /// it is the headphone-jack input (by UID on Apple silicon, by data source on Intel), which
  /// stays live with the lid closed.
  static func route(transport: UInt32, uid: String, dataSource: UInt32?) -> DictationInputRoute {
    switch transport {
    case kAudioDeviceTransportTypeBuiltIn:
      let jack = uid.localizedCaseInsensitiveContains("Headphone")
        || dataSource == fourCC("emic") || dataSource == fourCC("line")
      return jack ? .other : .builtInMic
    case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
      return .bluetooth
    case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate,
         kAudioDeviceTransportTypeAutoAggregate, kAudioDeviceTransportTypeContinuityCaptureWired,
         kAudioDeviceTransportTypeContinuityCaptureWireless:
      return .virtualOrContinuity
    default:
      return .other
    }
  }

  static func fourCC(_ code: String) -> UInt32 {
    code.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
  }

  // MARK: - Live system state

  /// The microphone a dictation started now should record from.
  static func currentDictationUID(for selection: AudioInputSelection) -> String? {
    let priorityUIDs: [String]
    switch selection {
    case .systemDefault:
      priorityUIDs = []
    case .deviceUID(let selected):
      priorityUIDs = [selected] + AudioDeviceManager.inputPriorities().map(\.uid).filter { $0 != selected }
    }
    return resolve(
      priorityUIDs: priorityUIDs,
      devices: currentDevices(),
      systemDefaultUID: AudioDeviceManager.currentDefaultInputUID(),
      lidClosed: isLidClosed()
    )
  }

  /// The live route of one input, or nil when it is not connected.
  static func currentRoute(uid: String) -> DictationInputRoute? {
    AudioDeviceManager.deviceID(forUID: uid).map { liveRoute(of: $0, uid: uid) }
  }

  /// The inputs available now, classified.
  static func currentDevices(_ inputs: [AudioDeviceInfo] = AudioDeviceManager.availableInputDevices()) -> [Device] {
    inputs.compactMap { info in
      guard let id = AudioDeviceManager.deviceID(forUID: info.uid) else { return nil }
      return Device(uid: info.uid, route: liveRoute(of: id, uid: info.uid))
    }
  }

  private static func liveRoute(of id: AudioObjectID, uid: String) -> DictationInputRoute {
    route(
      transport: property(kAudioDevicePropertyTransportType, of: id, scope: kAudioObjectPropertyScopeGlobal) ?? 0,
      uid: uid,
      dataSource: property(kAudioDevicePropertyDataSource, of: id, scope: kAudioDevicePropertyScopeInput)
    )
  }

  private static func property(
    _ selector: AudioObjectPropertySelector, of id: AudioObjectID, scope: AudioObjectPropertyScope
  ) -> UInt32? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain
    )
    guard AudioObjectHasProperty(id, &address) else { return nil }
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
  }

  /// True only on a MacBook whose lid is closed; desktops have no clamshell state.
  static func isLidClosed() -> Bool {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != IO_OBJECT_NULL else { return false }
    defer { IOObjectRelease(service) }
    let value = IORegistryEntryCreateCFProperty(
      service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0
    )?.takeRetainedValue()
    return (value as? Bool) ?? false
  }
}
