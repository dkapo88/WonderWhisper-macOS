import Foundation
import Testing
@testable import WonderWhisper

/// Seeded, deterministic interleavings over the real `RecordSyncEngine`: simulated Macs create,
/// edit, delete, re-save and trim records while the cloud evicts files, fails reads, keeps
/// conflict versions, and other Macs and the user act in the middle of a pass. After every Mac
/// syncs to quiescence the invariants must hold. A failure names its seed; rerun it with
/// `run(seed:limit:trace: true)` to get the event trace.
@Suite(.serialized)
struct RecordSyncInterleavingTests {
  struct Note: Codable, Equatable, Sendable {
    var text: String
  }

  /// SplitMix64: same seed, same run.
  struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
  }

  final class World: @unchecked Sendable {
    var rng: SeededGenerator
    var faults = true
    var depth = 0
    var tick = 0
    var counter = 0
    /// The newest content edit of every record ever made, by stamp.
    var latest: [UUID: (stamp: Double, text: String)] = [:]
    var stamps: [String: Double] = [:]
    /// Window ranking only: a version ranks by the date it first reached the cloud with, or
    /// before that by its latest re-save.
    var resaved: [UUID: Double] = [:]
    var uploadedAt: [String: Double] = [:]
    var deleted: Set<UUID> = []
    var trace: [String] = []
    var macs: [FuzzMac] = []
    var engines: [RecordSyncEngine<FuzzMac>] = []
    let cloud: FuzzCloud
    /// Per-Mac clock offsets, in stamps: Mac 1 runs ahead, Mac 2 behind.
    let skew: [Double] = [0, 120, -75]

    init(seed: UInt64, macCount: Int, limit: Int?) {
      rng = SeededGenerator(state: seed)
      cloud = FuzzCloud()
      cloud.world = self
      for index in 0..<macCount {
        let mac = FuzzMac(index: index, limit: limit, world: self)
        macs.append(mac)
        engines.append(RecordSyncEngine(local: mac, cloud: cloud, stateURL: nil))
      }
    }

    func chance(_ probability: Double) -> Bool {
      faults && Double.random(in: 0..<1, using: &rng) < probability
    }

    func stamp(_ mac: Int) -> Double {
      tick += 1
      return Double(tick * 3 + mac) + skew[mac] * 3
    }

    func newID() -> UUID {
      counter += 1
      return UUID(uuidString: String(format: "00000000-0000-4000-8000-%012llx", counter))!
    }

    /// Retention can discard an edit that never left its Mac. The newest version still held
    /// anywhere becomes the one every Mac should converge on.
    func retentionDropped(_ id: UUID) {
      var held = macs.compactMap { $0.records[id]?.text }
      held += cloud.allTexts(id)
      guard let current = latest[id], !held.contains(current.text) else { return }
      let best = held.compactMap { text in stamps[text].map { (stamp: $0, text: text) } }
        .max { $0.stamp < $1.stamp }
      latest[id] = best
    }

    func pick(_ mac: Int) -> UUID? {
      let ids = macs[mac].records.keys.sorted { $0.uuidString < $1.uuidString }
      return ids.isEmpty ? nil : ids[Int.random(in: 0..<ids.count, using: &rng)]
    }

    /// One user action on a Mac (never a sync).
    func userAction(_ mac: Int, allowTrim: Bool) async {
      let local = macs[mac]
      switch Int.random(in: 0..<(allowTrim ? 6 : 5), using: &rng) {
      case 0, 1:
        let id = newID()
        let stamp = stamp(mac)
        counter += 1
        let text = "t\(counter)"
        local.records[id] = (text, stamp)
        latest[id] = (stamp, text)
        stamps[text] = stamp
        trace.append("M\(mac) create \(id.uuidString.suffix(3)) \(text) @\(stamp)")
      case 2:
        guard let id = pick(mac) else { return }
        let stamp = stamp(mac)
        counter += 1
        let text = "t\(counter)"
        local.records[id] = (text, stamp)
        stamps[text] = stamp
        if stamp > latest[id]?.stamp ?? -.infinity {
          latest[id] = (stamp, text)
          resaved[id] = nil
        }
        trace.append("M\(mac) edit \(id.uuidString.suffix(3)) \(text) @\(stamp)")
      case 3:
        guard let id = pick(mac) else { return }
        local.records.removeValue(forKey: id)
        deleted.insert(id)
        trace.append("M\(mac) delete \(id.uuidString.suffix(3))")
        await engines[mac].noteDeleted(id, at: Date(timeIntervalSince1970: stamp(mac)))
      case 4:
        // A re-save that changes only local fields (an export): newer date, same content.
        guard let id = pick(mac), let record = local.records[id] else { return }
        let stamp = stamp(mac)
        local.records[id] = (record.text, stamp)
        // Before its first upload a re-save legitimately moves the record's date forward.
        if latest[id]?.text == record.text { resaved[id] = max(resaved[id] ?? stamp, stamp) }
        trace.append("M\(mac) resave \(id.uuidString.suffix(3))")
      default:
        trace.append("M\(mac) trim")
        local.trimToLimit()
      }
    }

    /// Called at every await point inside a pass on `mac`: another Mac acts or syncs, the user
    /// acts on this Mac, or sync is turned off mid-pass.
    func interleave(_ mac: Int, editing id: UUID? = nil) async {
      guard depth == 0, chance(0.25) else { return }
      depth += 1
      defer { depth -= 1 }
      if let id, macs[mac].records[id] != nil, chance(0.3) {
        // The user edits the very record this pass is reading.
        let stamp = stamp(mac)
        counter += 1
        let text = "t\(counter)"
        macs[mac].records[id] = (text, stamp)
        stamps[text] = stamp
        if stamp > latest[id]?.stamp ?? -.infinity {
          latest[id] = (stamp, text)
          resaved[id] = nil
        }
        trace.append("  M\(mac) edits \(id.uuidString.suffix(3)) while it is read: \(text) @\(stamp)")
        return
      }
      switch Int.random(in: 0..<4, using: &rng) {
      case 0:
        let other = (mac + 1 + Int.random(in: 0..<(macs.count - 1), using: &rng)) % macs.count
        trace.append("  >> nested pass M\(other) inside M\(mac)")
        _ = try? await engines[other].sync()
        trace.append("  << nested done")
      case 1:
        let other = (mac + 1 + Int.random(in: 0..<(macs.count - 1), using: &rng)) % macs.count
        await userAction(other, allowTrim: macs[other].limit != nil)
      case 2:
        await userAction(mac, allowTrim: macs[mac].limit != nil)
      default:
        trace.append("  cancel M\(mac) pass")
        withUnsafeCurrentTask { $0?.cancel() }
      }
    }

    func pass(_ mac: Int) async -> RecordSyncSummary? {
      let engine = engines[mac]
      trace.append("M\(mac) pass")
      let result = await Task { try? await engine.sync() }.value
      trace.append("M\(mac) pass done \(result.map { "up\($0.uploaded) down\($0.downloaded) rm\($0.removedLocally)" } ?? "threw")")
      return result
    }
  }

  final class FuzzCloud: RecordSyncCloud, @unchecked Sendable {
    weak var world: World?
    var files: [String: (data: Data, date: Date)] = [:]
    var conflicts: [String: [Data]] = [:]
    private var evicted: Set<String> = []
    private var clock = 0.0

    private func nextDate() -> Date {
      clock += 1
      return Date(timeIntervalSince1970: clock)
    }

    var isAvailable: Bool { true }

    func list() throws -> [String: Date] {
      evicted = []
      var listed: [String: Date] = [:]
      for name in files.keys.sorted() {
        if world?.chance(0.1) == true {
          evicted.insert(name) // not downloaded to this Mac yet
          world?.trace.append("  evicted \(name.prefix(36).suffix(3))")
          listed[name] = .distantPast
        } else {
          listed[name] = conflicts[name]?.isEmpty == false ? .distantFuture : files[name]?.date
        }
      }
      return listed
    }

    func read(_ name: String) throws -> [Data] {
      guard let file = files[name], !evicted.contains(name) else {
        throw CocoaError(.fileReadUnknown)
      }
      if world?.chance(0.05) == true {
        world?.trace.append("  unreadable \(name.prefix(36).suffix(3))")
        throw CocoaError(.fileReadUnknown)
      }
      return [file.data] + (conflicts[name] ?? [])
    }

    func resolveConflicts(_ name: String, read: [Data]) {
      for data in read {
        if let index = conflicts[name]?.firstIndex(of: data) { conflicts[name]?.remove(at: index) }
      }
      if conflicts[name]?.isEmpty == true { conflicts.removeValue(forKey: name) }
    }

    func write(
      _ data: Data, to name: String, unless superseded: ((Data) -> Bool)?
    ) throws -> Date? {
      if let superseded, let current = files[name]?.data, superseded(current) { return nil }
      if let env = try? RecordSyncEngine<FuzzMac>.decode(data), let text = env.record?.text,
         world?.uploadedAt[text] == nil {
        world?.uploadedAt[text] = env.modifiedAt.timeIntervalSince1970
      }
      if files[name] != nil, world?.chance(0.08) == true {
        // iCloud kept the other Mac's copy as current and this one as a conflict version.
        conflicts[name, default: []].append(data)
        world?.trace.append("  write became conflict \(name.prefix(36).suffix(3))")
        let returned = nextDate()
        // Other Macs may see the conflict version arrive without the current file changing.
        if world?.chance(0.5) == true { files[name]?.date = nextDate() }
        return returned
      }
      let date = nextDate()
      files[name] = (data, date)
      if let env = try? RecordSyncEngine<FuzzMac>.decode(data) {
        world?.trace.append("  cloud write \(name.prefix(36).suffix(3)) "
          + (env.deleted ? "TOMB" : env.record?.text ?? "") + " @\(env.modifiedAt.timeIntervalSince1970)")
      }
      return date
    }

    func allTexts(_ id: UUID) -> [String] {
      let name = RecordSyncEngine<FuzzMac>.fileName(id)
      return ([files[name]?.data].compactMap { $0 } + (conflicts[name] ?? [])).compactMap {
        (try? RecordSyncEngine<FuzzMac>.decode($0))?.record?.text
      }
    }

    func liveTexts() -> [UUID: String] {
      var texts: [UUID: String] = [:]
      for (name, file) in files {
        guard let id = RecordSyncEngine<FuzzMac>.id(fromFileName: name),
              let envelope = try? RecordSyncEngine<FuzzMac>.decode(file.data),
              let record = envelope.record, !envelope.deleted else { continue }
        texts[id] = record.text
      }
      return texts
    }
  }

  final class FuzzMac: RecordSyncLocal, @unchecked Sendable {
    let index: Int
    let limit: Int?
    unowned let world: World
    var records: [UUID: (text: String, date: Double)] = [:]

    init(index: Int, limit: Int?, world: World) {
      self.index = index
      self.limit = limit
      self.world = world
    }

    /// History retention: keep the newest `limit` by date, no tombstones.
    func trimToLimit() {
      guard let limit else { return }
      let newest = records.sorted {
        $0.value.date != $1.value.date ? $0.value.date > $1.value.date
          : $0.key.uuidString < $1.key.uuidString
      }
      for (id, _) in newest.dropFirst(limit) {
        records.removeValue(forKey: id)
        world.retentionDropped(id)
      }
    }

    func list() async -> [UUID: Date]? {
      records.mapValues { Date(timeIntervalSince1970: $0.date) }
    }

    func windowLimit() async -> Int? { limit }

    func read(_ id: UUID) async -> Note? {
      await world.interleave(index, editing: id)
      return records[id].map { Note(text: $0.text) }
    }

    func write(_ record: Note, id: UUID, modifiedAt: Date, expected: Date?) async -> Bool {
      await world.interleave(index)
      let current = records[id].map { Date(timeIntervalSince1970: $0.date) }
      guard HistorySyncLocal.matches(current, expected) else { return false }
      records[id] = (record.text, modifiedAt.timeIntervalSince1970)
      return true
    }

    func remove(_ id: UUID) async -> Bool {
      await world.interleave(index)
      records.removeValue(forKey: id)
      return true
    }
  }

  /// Runs one seed and returns the first broken invariant, if any.
  static func run(
    seed: UInt64, macCount: Int = 3, steps: Int = 60, limit: Int? = nil, trace: Bool = false
  ) async -> String? {
    let world = World(seed: seed, macCount: macCount, limit: limit)
    if trace {
      let problem = await runWorld(world, macCount: macCount, steps: steps, limit: limit)
      return (problem ?? "ok") + "\n" + world.trace.joined(separator: "\n")
    }
    return await runWorld(world, macCount: macCount, steps: steps, limit: limit)
  }

  static func runWorld(_ world: World, macCount: Int, steps: Int, limit: Int?) async -> String? {
    for _ in 0..<steps {
      let mac = Int.random(in: 0..<macCount, using: &world.rng)
      if Int.random(in: 0..<3, using: &world.rng) == 0 {
        _ = await world.pass(mac)
      } else {
        await world.userAction(mac, allowTrim: limit != nil)
      }
    }

    // Quiescence: no faults, every Mac syncs until a whole round changes nothing.
    world.faults = false
    world.trace.append("--- quiescence")
    var quiet = false
    for _ in 0..<30 where !quiet {
      quiet = true
      for mac in 0..<macCount {
        guard let summary = await world.pass(mac) else { return "pass threw" }
        if summary.uploaded + summary.downloaded + summary.removedLocally > 0 {
          quiet = false
        }
      }
    }
    guard quiet else { return "never settled (sync loop)" }

    let cloudLive = world.cloud.liveTexts()
    for id in world.deleted {
      if world.macs.contains(where: { $0.records[id] != nil }) || cloudLive[id] != nil {
        return "deleted record \(id) came back"
      }
    }
    // With retention only the newest `limit` records sync; older ones may differ between Macs.
    let live = world.latest.filter { !world.deleted.contains($0.key) }
    let rank = { (id: UUID) -> Double in
      guard let version = live[id] else { return 0 }
      return world.uploadedAt[version.text]
        ?? max(version.stamp, world.resaved[id] ?? -.infinity)
    }
    let window = Set(live.keys.sorted { rank($0) > rank($1) }.prefix(limit ?? .max))
    for (id, text) in cloudLive where window.contains(id) && text != world.latest[id]?.text {
      let global = live.sorted { $0.value.stamp > $1.value.stamp }
        .map { "\($0.key.uuidString.suffix(3))=\($0.value.text)@\($0.value.stamp)" }
      let macs = world.macs.map { mac in
        mac.records.sorted { $0.value.date > $1.value.date }
          .map { "\($0.key.uuidString.suffix(3))=\($0.value.text)@\($0.value.date)" }
      }
      return "cloud holds a stale version of \(id): \(text)\nglobal \(global)\nmacs \(macs)"
    }
    if limit != nil {
      for mac in world.macs {
        for id in window {
          if let text = mac.records[id]?.text, text != world.latest[id]?.text {
            let mine = mac.records.sorted { $0.value.date > $1.value.date }
              .map { "\($0.key.uuidString.suffix(3))=\($0.value.text)@\($0.value.date)" }
            let global = live.sorted { $0.value.stamp > $1.value.stamp }
              .map { "\($0.key.uuidString.suffix(3))=\($0.value.text)@\($0.value.stamp)" }
            return "Mac \(mac.index) holds a stale version of \(id)\nmine \(mine)\nglobal \(global)"
          }
        }
      }
      return nil
    }
    let expected = world.latest.filter { !world.deleted.contains($0.key) }.mapValues(\.text)
    for mac in world.macs {
      let texts = mac.records.mapValues(\.text)
      if texts != expected {
        let missing = Set(expected.keys).subtracting(texts.keys).count
        let extra = Set(texts.keys).subtracting(expected.keys).count
        return "Mac \(mac.index) differs: \(missing) missing, \(extra) extra, "
          + "\(texts.filter { expected[$0.key] != nil && expected[$0.key] != $0.value }.count) stale"
      }
    }
    return nil
  }

  @Test func randomInterleavingsConvergeWithoutLossOrResurrection() async {
    var failures: [String] = []
    for seed in UInt64(1)...500 {
      if let problem = await Self.run(seed: seed) { failures.append("seed \(seed): \(problem)") }
    }
    #expect(failures.isEmpty, "\(failures.prefix(5).joined(separator: "\n"))")
  }

  @Test func randomInterleavingsWithRetentionNeverResurrectOrLoop() async {
    var failures: [String] = []
    for seed in UInt64(1001)...1500 {
      if let problem = await Self.run(seed: seed, limit: 4) {
        failures.append("seed \(seed): \(problem)")
      }
    }
    #expect(failures.isEmpty, "\(failures.prefix(5).joined(separator: "\n"))")
  }
}
