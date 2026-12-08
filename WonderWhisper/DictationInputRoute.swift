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

  /// The UID to record from, or nil when no usable input exists (a closed lid's mic alone is
  /// not usable: it records silence).
  /// - Parameters:
  ///   - priorityUIDs: the user's explicit order (empty when following the system default).
  ///   - devices: the inputs available now.
  static func resolve(
    priorityUIDs: [String],
    devices: [Device],
    systemDefaultUID: String?,
    lidClosed: Bool
  ) -> String? {
    // Inputs could not be listed: follow the default as before, except with the lid closed,
    // where the default may be the disconnected built-in mic.
    guard !devices.isEmpty else { return lidClosed ? nil : systemDefaultUID }
    func route(_ uid: String) -> DictationInputRoute? { devices.first { $0.uid == uid }?.route }
    func usable(_ uid: String) -> Bool {
      guard let route = route(uid) else { return false }
      return !(lidClosed && route == .builtInMic)
    }
    if let chosen = priorityUIDs.first(where: usable) { return chosen }
    if let systemUID = systemDefaultUID, usable(systemUID), route(systemUID) != .bluetooth { return systemUID }

    // The default is a headset, the closed lid's mic, or not reported: a wired or built-in mic
    // stands in, else a headset (the default one first).
    let builtIn = lidClosed ? nil : devices.first { $0.route == .builtInMic }
    if let standIn = builtIn ?? devices.first(where: { $0.route == .other }) { return standIn.uid }
    if let systemUID = systemDefaultUID, route(systemUID) == .bluetooth { return systemUID }
    return devices.first { $0.route == .bluetooth }?.uid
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

  /// One snapshot of what the resolver decides from.
  struct Inputs {
    var priorityUIDs: [String]
    var devices: [Device]
    var systemDefaultUID: String?
    var lidClosed: Bool

    var resolved: String? {
      DictationInputRoute.resolve(
        priorityUIDs: priorityUIDs, devices: devices, systemDefaultUID: systemDefaultUID, lidClosed: lidClosed
      )
    }

    /// The mic to try after `uid` failed to open. Only a mic the user chose falls back, by the
    /// same rules without it; a failed automatic stand-in fails the start rather than open a
    /// device the rules passed over.
    func fallback(afterFailureOf uid: String) -> String? {
      guard priorityUIDs.contains(uid) else { return nil }
      var rest = self
      rest.priorityUIDs.removeAll { $0 == uid }
      rest.devices.removeAll { $0.uid == uid }
      // Never the same mic again (it can come back as the default when nothing else is listed).
      guard !rest.devices.isEmpty, let next = rest.resolved, next != uid else { return nil }
      return next
    }

    /// The system's inputs now, for a dictation starting with `selection`.
    static func current(for selection: AudioInputSelection) -> Inputs {
      let priorityUIDs: [String]
      switch selection {
      case .systemDefault:
        priorityUIDs = []
      case .deviceUID(let selected):
        priorityUIDs = [selected] + AudioDeviceManager.inputPriorities().map(\.uid).filter { $0 != selected }
      }
      return Inputs(
        priorityUIDs: priorityUIDs,
        devices: currentDevices(),
        systemDefaultUID: AudioDeviceManager.currentDefaultInputUID(),
        lidClosed: isLidClosed()
      )
    }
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
