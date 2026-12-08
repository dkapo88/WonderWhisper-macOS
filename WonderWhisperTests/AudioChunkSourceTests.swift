import Foundation
import Testing
@testable import WonderWhisper

struct AudioChunkSourceTests {
  private static func collect(_ stream: AsyncStream<Data>) async -> [Data] {
    var out: [Data] = []
    for await chunk in stream { out.append(chunk) }
    return out
  }

  private static func frame(_ value: UInt8, count: Int = 3_200) -> Data {
    Data(repeating: value, count: count)
  }

  @Test func chunksArriveWholeAndInOrder() async {
    let source = AudioChunkSource()
    let stream = source.startSession()
    let sent = [Self.frame(1), Self.frame(2, count: 640), Self.frame(3, count: 1)]
    for chunk in sent { source.send(chunk) }
    source.finish()
    #expect(await Self.collect(stream) == sent)
  }

  @Test func partialFinalChunkIsDeliveredBeforeTheStreamEnds() async {
    let source = AudioChunkSource()
    let stream = source.startSession()
    source.send(Self.frame(7))
    source.send(Self.frame(8))
    source.send(Self.frame(9, count: 123))
    source.finish()
    let received = await Self.collect(stream)
    #expect(received.map(\.count) == [3_200, 3_200, 123])
    #expect(received.last == Self.frame(9, count: 123))
  }

  @Test func finishingWithoutAudioEndsTheStreamEmpty() async {
    let source = AudioChunkSource()
    let stream = source.startSession()
    source.finish()
    #expect(await Self.collect(stream).isEmpty)
  }

  @Test func emptyDataIsNeverYielded() async {
    let source = AudioChunkSource()
    let stream = source.startSession()
    source.send(Data())
    source.send(Self.frame(4))
    source.send(Data())
    source.finish()
    #expect(await Self.collect(stream) == [Self.frame(4)])
  }

  @Test func chunksSentBeforeTheConsumerStartsAreBuffered() async {
    let source = AudioChunkSource()
    let stream = source.startSession()
    let sent = (0..<500).map { Self.frame(UInt8($0 % 250), count: 4) }
    for chunk in sent { source.send(chunk) }
    source.finish()
    #expect(await Self.collect(stream) == sent)
  }

  @Test func startingANewSessionEndsThePreviousStream() async {
    let source = AudioChunkSource()
    let first = source.startSession()
    source.send(Self.frame(1))
    let second = source.startSession()
    source.send(Self.frame(2))
    source.finish()
    #expect(await Self.collect(first) == [Self.frame(1)])
    #expect(await Self.collect(second) == [Self.frame(2)])
  }

  @Test func finishIsIdempotentAndSafeBeforeAnySession() async {
    let source = AudioChunkSource()
    source.finish()
    source.send(Self.frame(1))
    let stream = source.startSession()
    source.finish()
    source.finish()
    source.send(Self.frame(2))
    #expect(await Self.collect(stream).isEmpty)
  }

  @Test func concurrentProducersLoseNothingAndKeepPerProducerOrder() async {
    let source = AudioChunkSource()
    let stream = source.startSession()
    let producers = 8
    let perProducer = 500
    DispatchQueue.concurrentPerform(iterations: producers) { producer in
      for sequence in 0..<perProducer {
        var payload = Data()
        withUnsafeBytes(of: UInt16(producer)) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(sequence)) { payload.append(contentsOf: $0) }
        source.send(payload)
      }
    }
    source.finish()
    let received = await Self.collect(stream)
    #expect(received.count == producers * perProducer)
    var lastSequence: [UInt16: Int] = [:]
    for payload in received {
      let producer = payload.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt16.self) }
      let sequence = Int(payload.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self) })
      #expect(sequence > (lastSequence[producer] ?? -1))
      lastSequence[producer] = sequence
    }
  }

  // MARK: - Bounded queue (Soniox) and send results

  private static let sonioxPolicy = AsyncStream<Data>.Continuation.BufferingPolicy.bufferingNewest(6_000)

  @Test func boundedQueueDropsTheOldestChunkAndReportsIt() async {
    let source = AudioChunkSource(bufferingPolicy: Self.sonioxPolicy)
    let stream = source.startSession()
    var results: [AudioChunkSource.SendResult] = []
    for index in 0..<6_001 {
      results.append(source.send(Data([UInt8(index % 251), UInt8(index / 251)])))
    }
    source.finish()
    #expect(results.dropLast().allSatisfy { $0 == .enqueued })
    #expect(results.last == .dropped)
    let received = await Self.collect(stream)
    #expect(received.count == 6_000)
    #expect(received.first == Data([1, 0]))
  }

  @Test func sendResultsDescribeTheSessionState() async {
    let source = AudioChunkSource(bufferingPolicy: Self.sonioxPolicy)
    #expect(source.send(Self.frame(1)) == .terminated)
    #expect(source.send(Data()) == .enqueued)
    let stream = source.startSession()
    #expect(source.send(Self.frame(2)) == .enqueued)
    #expect(source.send(Data()) == .enqueued)
    source.finish()
    #expect(source.send(Self.frame(3)) == .terminated)
    #expect(await Self.collect(stream) == [Self.frame(2)])
  }
}
