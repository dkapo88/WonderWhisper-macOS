import Foundation
import AudioToolbox
import CoreAudio

/// The output's volume as a list of values (one per controlled channel). The Core Audio version
/// below is the only real one; tests use a fake, so the suite never touches the Mac's volume.
protocol OutputVolumeControl: AnyObject {
  /// A mute switch rather than a volume: written once, never ramped.
  var isStepped: Bool { get }
  func read() -> [Float]?
  func write(_ values: [Float]) -> Bool
}

/// Which Core Audio control lowers an output without flattening its left/right balance.
enum OutputVolumeChoice: Equatable {
  case channels([AudioObjectPropertyElement])
  case mainScalar
  case virtualMain
  case mute
  case none

  enum Probe: Equatable { case absent, readOnly, settable }

  /// Per-channel volumes when every present channel is settable (absent ones are skipped). A
  /// present read-only channel would leave the balance lopsided, so the device's virtual main
  /// volume is used instead. Without channel volumes: the main scalar, virtual main, then mute.
  static func choose(
    channels: [Probe], mainScalar: Probe, virtualMain: Probe, mute: Probe
  ) -> OutputVolumeChoice {
    if channels.contains(.readOnly) {
      if virtualMain == .settable { return .virtualMain }
      return mute == .settable ? .mute : .none
    }
    let settable = channels.indices.filter { channels[$0] == .settable }
    if !settable.isEmpty { return .channels(settable.map { AudioObjectPropertyElement($0 + 1) }) }
    if mainScalar == .settable { return .mainScalar }
    if virtualMain == .settable { return .virtualMain }
    return mute == .settable ? .mute : .none
  }
}

/// The default output's volume through public Core Audio calls.
final class CoreAudioOutputVolume: OutputVolumeControl {
  private let device: AudioDeviceID
  private let choice: OutputVolumeChoice

  var isStepped: Bool { choice == .mute }

  /// Nil when the device has no control that can lower it.
  init?(device: AudioDeviceID) {
    let main = kAudioObjectPropertyElementMain
    let channels = (0..<Self.outputChannelCount(device)).map {
      Self.probe(device, kAudioDevicePropertyVolumeScalar, element: AudioObjectPropertyElement($0 + 1))
    }
    let choice = OutputVolumeChoice.choose(
      channels: channels,
      mainScalar: Self.probe(device, kAudioDevicePropertyVolumeScalar, element: main),
      virtualMain: Self.probe(
        device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, element: main
      ),
      mute: Self.probe(device, kAudioDevicePropertyMute, element: main)
    )
    guard choice != .none else { return nil }
    self.device = device
    self.choice = choice
  }

  func read() -> [Float]? {
    var values: [Float] = []
    for element in elements {
      guard let value = readValue(element) else { return nil }
      values.append(value)
    }
    return values
  }

  func write(_ values: [Float]) -> Bool {
    guard values.count == elements.count else { return false }
    return zip(elements, values).allSatisfy { writeValue($1, element: $0) }
  }

  private var elements: [AudioObjectPropertyElement] {
    if case .channels(let channels) = choice { return channels }
    return [kAudioObjectPropertyElementMain]
  }

  private func readValue(_ element: AudioObjectPropertyElement) -> Float? {
    switch choice {
    case .mute:
      var muted = UInt32(0)
      var size = UInt32(MemoryLayout<UInt32>.size)
      var addr = CoreAudioProperty.address(kAudioDevicePropertyMute, element: element)
      guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &muted) == noErr else { return nil }
      return muted == 0 ? 1 : 0
    case .virtualMain:
      var value = Float32(0)
      var size = UInt32(MemoryLayout<Float32>.size)
      var addr = CoreAudioProperty.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
      guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr else { return nil }
      return value
    default:
      var value = Float32(0)
      var size = UInt32(MemoryLayout<Float32>.size)
      var addr = CoreAudioProperty.address(kAudioDevicePropertyVolumeScalar, element: element)
      guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr else { return nil }
      return value
    }
  }

  private func writeValue(_ value: Float, element: AudioObjectPropertyElement) -> Bool {
    let size = UInt32(MemoryLayout<Float32>.size)
    switch choice {
    case .mute:
      // A mute switch: anything below half volume means muted.
      var muted = UInt32(value < 0.5 ? 1 : 0)
      var addr = CoreAudioProperty.address(kAudioDevicePropertyMute, element: element)
      return AudioObjectSetPropertyData(
        device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &muted
      ) == noErr
    case .virtualMain:
      var scalar = Float32(max(0, min(1, value)))
      var addr = CoreAudioProperty.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
      return AudioObjectSetPropertyData(device, &addr, 0, nil, size, &scalar) == noErr
    default:
      var scalar = Float32(max(0, min(1, value)))
      var addr = CoreAudioProperty.address(kAudioDevicePropertyVolumeScalar, element: element)
      return AudioObjectSetPropertyData(device, &addr, 0, nil, size, &scalar) == noErr
    }
  }

  private static func probe(
    _ device: AudioDeviceID, _ selector: AudioObjectPropertySelector,
    element: AudioObjectPropertyElement
  ) -> OutputVolumeChoice.Probe {
    var addr = CoreAudioProperty.address(selector, element: element)
    guard AudioObjectHasProperty(device, &addr) else { return .absent }
    var settable = DarwinBoolean(false)
    guard AudioObjectIsPropertySettable(device, &addr, &settable) == noErr, settable.boolValue else {
      return .readOnly
    }
    return .settable
  }

  /// Output channels across the device's output streams (capped; volume rarely goes past 2).
  private static func outputChannelCount(_ device: AudioDeviceID) -> Int {
    var addr = CoreAudioProperty.address(kAudioDevicePropertyStreamConfiguration)
    var size = UInt32(0)
    guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else {
      return 0
    }
    let raw = UnsafeMutableRawPointer.allocate(
      byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return min(32, list.reduce(0) { $0 + Int($1.mNumberChannels) })
  }
}
