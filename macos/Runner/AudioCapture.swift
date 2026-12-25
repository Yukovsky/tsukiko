import AVFoundation
import Foundation

/// Writes 16 kHz mono 16-bit little-endian PCM frames into a standard RIFF WAV file.
final class WavFileWriter {
  private let url: URL
  private var handle: FileHandle?
  private var dataBytes: UInt32 = 0
  private let lock = NSLock()
  let sampleRate: UInt32
  let channels: UInt16
  let bitsPerSample: UInt16

  init(url: URL, sampleRate: UInt32 = 16000, channels: UInt16 = 1, bitsPerSample: UInt16 = 16) throws {
    self.url = url
    self.sampleRate = sampleRate
    self.channels = channels
    self.bitsPerSample = bitsPerSample
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let fh = try FileHandle(forWritingTo: url)
    fh.write(Self.header(dataBytes: 0, sampleRate: sampleRate, channels: channels, bitsPerSample: bitsPerSample))
    self.handle = fh
  }

  func append(_ pcmData: Data) {
    guard !pcmData.isEmpty else { return }
    lock.lock()
    defer { lock.unlock() }
    guard let fh = handle else { return }
    fh.write(pcmData)
    let added = UInt32(min(pcmData.count, Int(UInt32.max - dataBytes)))
    dataBytes &+= added
  }

  func close() {
    lock.lock()
    defer { lock.unlock() }
    guard let fh = handle else { return }
    handle = nil
    let hdr = Self.header(
      dataBytes: dataBytes,
      sampleRate: sampleRate,
      channels: channels,
      bitsPerSample: bitsPerSample)
    do {
      try fh.seek(toOffset: 0)
      fh.write(hdr)
      try fh.close()
    } catch {
      try? fh.close()
    }
  }

  var writtenDataBytes: UInt32 {
    lock.lock()
    defer { lock.unlock() }
    return dataBytes
  }

  static func header(
    dataBytes: UInt32,
    sampleRate: UInt32 = 16000,
    channels: UInt16 = 1,
    bitsPerSample: UInt16 = 16
  ) -> Data {
    var d = Data(capacity: 44)
    let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
    let blockAlign = channels * (bitsPerSample / 8)
    let riffSize = UInt32(36) &+ dataBytes

    func appendU16(_ v: UInt16) {
      var le = v.littleEndian
      withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    func appendU32(_ v: UInt32) {
      var le = v.littleEndian
      withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    d.append(contentsOf: "RIFF".utf8)
    appendU32(riffSize)
    d.append(contentsOf: "WAVE".utf8)
    d.append(contentsOf: "fmt ".utf8)
    appendU32(16) // PCM fmt chunk size
    appendU16(1)  // PCM format
    appendU16(channels)
    appendU32(sampleRate)
    appendU32(byteRate)
    appendU16(blockAlign)
    appendU16(bitsPerSample)
    d.append(contentsOf: "data".utf8)
    appendU32(dataBytes)
    return d
  }
}

/// Real-time 16 kHz mono Int16 audio capture using AVAudioEngine.
///
/// Supports:
/// - Simultaneous WAV file recording (for history, rescue, and batch fallback)
/// - Live PCM16 chunk streaming (for real-time WebSocket ASR)
/// - Hardware-accelerated macOS System Audio Cancellation (VoiceProcessingIO AEC)
///   with background pre-warming so mic startup takes ~50-80 ms instead of 1.5-3 s.
final class AudioCaptureSession {
  private let audioQueue = DispatchQueue(label: "app.yuko.tsukiko.audio-capture", qos: .userInitiated)
  private var engine: AVAudioEngine?
  private var engineEchoCancellation = false
  private var enginePrepared = false
  private var configObserver: NSObjectProtocol?
  private var keepWarmEchoCancellation = false

  private var writer: WavFileWriter?
  private var converter: AVAudioConverter?
  private var onPcmChunk: ((Data) -> Void)?
  private var streamPcm = false
  private let targetFormat = AVAudioFormat(
    commonFormat: .pcmFormatInt16,
    sampleRate: 16000,
    channels: 1,
    interleaved: true)!

  private let stateLock = NSLock()
  private var _isRecording = false
  private var _averagePowerDb: Double = -160.0
  private var _voiceProcessingActive = false
  private var pcmAccumulator = Data()
  /// ~100 ms of 16 kHz mono Int16 = 1600 samples = 3200 bytes.
  private static let streamChunkBytes = 3200

  deinit {
    if let observer = configObserver {
      NotificationCenter.default.removeObserver(observer)
    }
    teardownEngineLocked()
  }

  var isRecording: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return _isRecording
  }

  var averagePowerDb: Double {
    stateLock.lock()
    defer { stateLock.unlock() }
    return _averagePowerDb
  }

  var isVoiceProcessingActive: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return _voiceProcessingActive
  }

  /// Pre-warm (or release) the VoiceProcessingIO AVAudioEngine off the main thread.
  /// Cold VoiceProcessingIO initialization takes ~1.3-2.5 s because macOS builds
  /// a hardware aggregate device; once prepared, subsequent `start()` calls take ~50-80 ms
  /// while keeping the microphone idle (not running) between recordings.
  func prewarm(echoCancellation: Bool) {
    audioQueue.async { [weak self] in
      guard let self else { return }
      self.keepWarmEchoCancellation = echoCancellation
      guard !self.isRecording else { return }
      if echoCancellation {
        if self.engine != nil && self.engineEchoCancellation && self.enginePrepared {
          return
        }
        do {
          try self.prepareEngineLocked(echoCancellation: true)
        } catch {
          NSLog("tsukiko: VoiceProcessingIO prewarm failed: \(error.localizedDescription)")
        }
      } else {
        if self.engine != nil && self.engineEchoCancellation {
          self.teardownEngineLocked()
        }
      }
    }
  }

  func startAsync(
    url: URL,
    echoCancellation: Bool,
    streamPcm: Bool,
    onPcmChunk: ((Data) -> Void)? = nil,
    completion: @escaping (Error?) -> Void
  ) {
    audioQueue.async { [weak self] in
      guard let self else {
        DispatchQueue.main.async { completion(nil) }
        return
      }
      do {
        try self.startLocked(
          url: url,
          echoCancellation: echoCancellation,
          streamPcm: streamPcm,
          onPcmChunk: onPcmChunk)
        DispatchQueue.main.async { completion(nil) }
      } catch {
        DispatchQueue.main.async { completion(error) }
      }
    }
  }

  func start(
    url: URL,
    echoCancellation: Bool,
    streamPcm: Bool,
    onPcmChunk: ((Data) -> Void)? = nil
  ) throws {
    try audioQueue.sync {
      try self.startLocked(
        url: url,
        echoCancellation: echoCancellation,
        streamPcm: streamPcm,
        onPcmChunk: onPcmChunk)
    }
  }

  func stop() {
    audioQueue.sync {
      self.stopLocked()
    }
  }

  private func prepareEngineLocked(echoCancellation: Bool) throws {
    teardownEngineLocked()

    let engine = AVAudioEngine()
    let input = engine.inputNode

    var vpActive = false
    if echoCancellation {
      do {
        try input.setVoiceProcessingEnabled(true)
        input.isVoiceProcessingBypassed = false
        input.isVoiceProcessingAGCEnabled = false
        if #available(macOS 14.0, *) {
          input.voiceProcessingOtherAudioDuckingConfiguration =
            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
              enableAdvancedDucking: false,
              duckingLevel: .min)
        }
        vpActive = true
        NSLog("tsukiko: AVAudioEngine VoiceProcessingIO (system audio cancellation) prepared")
      } catch {
        NSLog("tsukiko: VoiceProcessingIO unavailable, falling back to standard input: \(error.localizedDescription)")
      }
    }

    let inputFormat = input.outputFormat(forBus: 0)
    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
      throw NSError(
        domain: "app.yuko.tsukiko.audio",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: "Invalid audio input format"])
    }

    guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
      throw NSError(
        domain: "app.yuko.tsukiko.audio",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: "Could not create AVAudioConverter"])
    }

    let tapBufferSize: AVAudioFrameCount = max(512, AVAudioFrameCount(inputFormat.sampleRate * 0.04))
    input.installTap(onBus: 0, bufferSize: tapBufferSize, format: inputFormat) { [weak self] buffer, _ in
      self?.process(buffer: buffer)
    }

    engine.prepare()

    self.engine = engine
    self.converter = converter
    self.engineEchoCancellation = echoCancellation
    self.enginePrepared = true

    stateLock.lock()
    _voiceProcessingActive = vpActive
    stateLock.unlock()

    // Invalidate and re-prepare if audio devices change (e.g. AirPods connected/disconnected).
    configObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: engine,
      queue: nil
    ) { [weak self] _ in
      self?.audioQueue.async { [weak self] in
        guard let self else { return }
        self.enginePrepared = false
        if !self.isRecording {
          self.teardownEngineLocked()
          if self.keepWarmEchoCancellation {
            try? self.prepareEngineLocked(echoCancellation: true)
          }
        }
      }
    }
  }

  private func teardownEngineLocked() {
    if let observer = configObserver {
      NotificationCenter.default.removeObserver(observer)
      configObserver = nil
    }
    if let engine {
      engine.inputNode.removeTap(onBus: 0)
      engine.stop()
    }
    engine = nil
    converter = nil
    enginePrepared = false
    engineEchoCancellation = false
    stateLock.lock()
    _voiceProcessingActive = false
    stateLock.unlock()
  }

  private func startLocked(
    url: URL,
    echoCancellation: Bool,
    streamPcm: Bool,
    onPcmChunk: ((Data) -> Void)?
  ) throws {
    if isRecording {
      stopLocked()
    }

    if engine == nil || !enginePrepared || engineEchoCancellation != echoCancellation {
      try prepareEngineLocked(echoCancellation: echoCancellation)
    }

    let writer = try WavFileWriter(url: url, sampleRate: 16000, channels: 1, bitsPerSample: 16)

    stateLock.lock()
    self.writer = writer
    self.streamPcm = streamPcm
    self.onPcmChunk = onPcmChunk
    _averagePowerDb = -160.0
    pcmAccumulator.removeAll(keepingCapacity: true)
    _isRecording = true
    stateLock.unlock()

    do {
      try engine?.start()
    } catch {
      // If cached engine failed to start (e.g. stale device route), rebuild once and retry.
      try prepareEngineLocked(echoCancellation: echoCancellation)
      try engine?.start()
    }
  }

  private func stopLocked() {
    stateLock.lock()
    let wasRecording = _isRecording
    _isRecording = false
    let trailing = pcmAccumulator
    pcmAccumulator.removeAll(keepingCapacity: false)
    let callback = onPcmChunk
    let shouldStream = streamPcm
    let activeWriter = writer
    writer = nil
    onPcmChunk = nil
    stateLock.unlock()

    engine?.stop()

    if wasRecording && shouldStream && !trailing.isEmpty {
      callback?(trailing)
    }
    activeWriter?.close()

    // Keep the prepared VoiceProcessingIO engine warm when system audio cancellation is enabled
    // so the next recording starts in ~50-80 ms. Tear down non-warm engines to free resources.
    if !enginePrepared || (!keepWarmEchoCancellation && engineEchoCancellation) || !engineEchoCancellation {
      teardownEngineLocked()
    }
  }

  private func process(buffer: AVAudioPCMBuffer) {
    stateLock.lock()
    let recording = _isRecording
    let activeWriter = writer
    let shouldStream = streamPcm
    stateLock.unlock()
    guard recording, let converter, buffer.frameLength > 0 else { return }

    let ratio = targetFormat.sampleRate / buffer.format.sampleRate
    let outCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
    guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
      return
    }

    var consumed = false
    var error: NSError?
    let status = converter.convert(to: converted, error: &error) { _, outStatus in
      if consumed {
        outStatus.pointee = .noDataNow
        return nil
      }
      consumed = true
      outStatus.pointee = .haveData
      return buffer
    }

    guard status != .error, error == nil, converted.frameLength > 0,
          let int16Ptr = converted.int16ChannelData?[0]
    else { return }

    let count = Int(converted.frameLength)
    let byteCount = count * MemoryLayout<Int16>.size
    let pcmData = Data(bytes: int16Ptr, count: byteCount)

    // Compute RMS dBFS on the 16 kHz Int16 signal.
    var sumSq: Double = 0
    for i in 0..<count {
      let s = Double(int16Ptr[i]) / 32768.0
      sumSq += s * s
    }
    let rms = sqrt(sumSq / Double(max(1, count)))
    let db = rms > 1e-8 ? max(-160.0, 20.0 * log10(rms)) : -160.0

    activeWriter?.append(pcmData)

    var chunkToEmit: Data?
    var callback: ((Data) -> Void)?
    stateLock.lock()
    _averagePowerDb = db
    if shouldStream, _isRecording {
      pcmAccumulator.append(pcmData)
      if pcmAccumulator.count >= Self.streamChunkBytes {
        chunkToEmit = pcmAccumulator
        pcmAccumulator = Data()
        callback = onPcmChunk
      }
    }
    stateLock.unlock()

    if let chunk = chunkToEmit {
      callback?(chunk)
    }
  }
}
