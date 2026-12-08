import Foundation
import CoreAudio

/// Where the Mac's sound is going. Headphones do not bleed into the microphone, so dictation
/// leaves their audio alone; speakers (and anything unreadable) get quieted.
enum OutputRoute: Equatable {
  case headphones
  case speakers
  case unknown

  /// Bluetooth (classic or LE), the built-in headphone jack, or the built-in headphone device.
  static func classify(transportType: UInt32?, dataSource: UInt32?, uid: String?) -> OutputRoute {
    if uid?.contains("BuiltInHeadphoneOutputDevice") == true { return .headphones }
    guard let transportType else { return .unknown }
    switch transportType {
    case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
      return .headphones
    case kAudioDeviceTransportTypeBuiltIn where dataSource == headphoneJackDataSource:
      return .headphones
    default:
      return .speakers
    }
  }

  /// `'hdpn'`: the built-in output's headphone-jack data source.
  static let headphoneJackDataSource: UInt32 = 0x6864_706E

  /// Classifies a live output device from its Core Audio properties.
  static func of(device: AudioDeviceID) -> OutputRoute {
    classify(
      transportType: CoreAudioProperty.uint32(device, kAudioDevicePropertyTransportType),
      dataSource: CoreAudioProperty.uint32(device, kAudioDevicePropertyDataSource),
      uid: CoreAudioProperty.string(device, kAudioDevicePropertyDeviceUID)
    )
  }
}

/// Small readers for output-scope Core Audio properties.
enum CoreAudioProperty {
  static func address(
    _ selector: AudioObjectPropertySelector,
    element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
    scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput
  ) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
  }

  static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
    var value = UInt32(0)
    var size = UInt32(MemoryLayout<UInt32>.size)
    var addr = address(selector)
    guard AudioObjectHasProperty(object, &addr),
          AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr else {
      return nil
    }
    return value
  }

  static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var addr = address(selector, scope: kAudioObjectPropertyScopeGlobal)
    guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr,
          let value else { return nil }
    return value.takeRetainedValue() as String
  }

  static func defaultOutputDevice() -> AudioDeviceID? {
    var deviceID = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var addr = address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
    let status = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID
    )
    guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
    return deviceID
  }
}
