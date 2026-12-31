import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// Hardware-accelerated HEVC (H.265) Annex-B stream decoder backed by Apple VideoToolbox.
/// Consumes live Annex-B chunks from `DisplayServiceClient`'s RTP stream and keeps the
/// latest decoded `CVPixelBuffer` ready for <15 ms zero-wait frame grabs.
public final class HEVCFrameDecoder: @unchecked Sendable {
  private let lock = NSLock()
  private var buffer = Data()
  private var vps: Data?
  private var sps: Data?
  private var pps: Data?
  private var formatDescription: CMVideoFormatDescription?
  private var session: VTDecompressionSession?
  private var latestPixelBuffer: CVPixelBuffer?
  private var decodedFrames: UInt64 = 0
  private var lastDecodeStatus: OSStatus = noErr
  private var usingSoftwareDecoder = false
  private var awaitingKeyframe = true
  private var lastDecodedInstant: ContinuousClock.Instant?
  private var frameTimestamp: Int64 = 0
  private var sessionGeneration: UInt64 = 0
  private let ciContext = CIContext(options: [.useSoftwareRenderer: true])

  private struct UncheckedSendableVTSession: @unchecked Sendable {
    let session: VTDecompressionSession
  }

  public init() {}

  deinit {
    reset()
  }

  public var decodedFrameCount: UInt64 {
    lock.withLock { decodedFrames }
  }

  public var lastStatus: OSStatus {
    lock.withLock { lastDecodeStatus }
  }

  public var isSoftwareFallbackActive: Bool {
    lock.withLock { usingSoftwareDecoder }
  }

  public var hasFrame: Bool {
    lock.withLock { latestPixelBuffer != nil }
  }

  /// Returns true when a frame was decoded within `maxAgeMs` milliseconds and decoder is healthy.
  public func hasFreshFrame(maxAgeMs: Int = 500) -> Bool {
    lock.withLock {
      guard latestPixelBuffer != nil, lastDecodeStatus == noErr, let inst = lastDecodedInstant else {
        return false
      }
      let c = inst.duration(to: .now).components
      let ageMs = Int(c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000)
      return ageMs <= maxAgeMs
    }
  }

  public func reset() {
    let oldSession: VTDecompressionSession? = lock.withLock {
      let old = session
      session = nil
      formatDescription = nil
      vps = nil
      sps = nil
      pps = nil
      latestPixelBuffer = nil
      usingSoftwareDecoder = false
      awaitingKeyframe = true
      lastDecodedInstant = nil
      lastDecodeStatus = noErr
      sessionGeneration &+= 1
      buffer.removeAll(keepingCapacity: false)
      return old
    }
    if let oldSession {
      VTDecompressionSessionInvalidate(oldSession)
    }
  }

  /// Feed Annex-B HEVC bytes (`0x00 0x00 0x00 0x01` framed NALUs).
  /// When `completeNALUs` is true (default for RTP depacketized chunks from `HevcDepacketizer`),
  /// every NALU in `chunk` including the final one is decoded immediately without waiting for a
  /// subsequent packet — essential when the screen is static after a keyframe.
  public func feedAnnexB(_ chunk: Data, completeNALUs: Bool = true) {
    guard !chunk.isEmpty else { return }
    let nalus: [Data] = lock.withLock {
      if completeNALUs {
        if buffer.isEmpty {
          return Self.splitAnnexBNALUs(chunk)
        }
        buffer.append(chunk)
        let all = Self.splitAnnexBNALUs(buffer)
        buffer.removeAll(keepingCapacity: true)
        return all
      }
      buffer.append(chunk)
      return Self.extractCompletedNALUs(from: &buffer)
    }
    guard !nalus.isEmpty else { return }

    var pendingVCL: [Data] = []
    for nalu in nalus {
      guard nalu.count >= 2 else { continue }
      let nalType = (nalu[0] >> 1) & 0x3F
      switch nalType {
      case 32:  // VPS
        flushVCL(&pendingVCL)
        updateParameterSet(vps: nalu)
      case 33:  // SPS
        flushVCL(&pendingVCL)
        updateParameterSet(sps: nalu)
      case 34:  // PPS
        flushVCL(&pendingVCL)
        updateParameterSet(pps: nalu)
      case 35:  // AUD (access unit delimiter)
        flushVCL(&pendingVCL)
      case 0...31:  // VCL slice (coded picture)
        // IRAP keyframes in HEVC are NAL types 16...21 (BLA/IDR/CRA).
        let isIRAP = (16...21).contains(nalType)
        let shouldAccept: Bool = lock.withLock {
          if isIRAP {
            awaitingKeyframe = false
            return true
          }
          return !awaitingKeyframe
        }
        if shouldAccept {
          pendingVCL.append(nalu)
        }
      default:
        break
      }
    }
    flushVCL(&pendingVCL)
  }

  /// Export the most recently decoded `CVPixelBuffer` as PNG or JPEG (<15 ms).
  /// Uses `VTCreateCGImageFromCVPixelBuffer` (safe in iOS background where Metal GPU queues are blocked)
  /// with a software `CIContext` fallback.
  public func latestFrame(asJPEG: Bool = false, quality: Double = 0.82) -> ScreenFrame? {
    guard let pb = lock.withLock({ latestPixelBuffer }) else { return nil }
    let width = CVPixelBufferGetWidth(pb)
    let height = CVPixelBufferGetHeight(pb)
    var vtCGImage: CGImage?
    let cgImage: CGImage?
    if VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &vtCGImage) == noErr,
      let vtCGImage
    {
      cgImage = vtCGImage
    } else {
      let ciImage = CIImage(cvPixelBuffer: pb)
      cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent)
    }
    guard let cgImage else { return nil }
    let data = NSMutableData()
    let uti = (asJPEG ? UTType.jpeg : UTType.png).identifier as CFString
    guard let dest = CGImageDestinationCreateWithData(data, uti, 1, nil) else { return nil }
    if asJPEG {
      let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
      CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
    } else {
      CGImageDestinationAddImage(dest, cgImage, nil)
    }
    guard CGImageDestinationFinalize(dest) else { return nil }
    return ScreenFrame(png: data as Data, width: width, height: height)
  }

  /// Expose raw Annex-B NALU parser for unit tests.
  public static func splitAnnexBNALUs(_ data: Data) -> [Data] {
    var copy = data
    var out = extractCompletedNALUs(from: &copy)
    if let range = copy.range(of: Data([0, 0, 0, 1])), range.upperBound < copy.count {
      out.append(copy.subdata(in: range.upperBound..<copy.count))
    }
    return out
  }

  // MARK: - Internal HEVC Parsing & VideoToolbox Decode

  private static func extractCompletedNALUs(from buf: inout Data) -> [Data] {
    var startOffsets: [Int] = []
    let count = buf.count
    if count < 5 { return [] }

    buf.withUnsafeBytes { raw in
      guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
      var i = 0
      while i + 3 < count {
        if ptr[i] == 0 && ptr[i + 1] == 0 && ptr[i + 2] == 0 && ptr[i + 3] == 1 {
          startOffsets.append(i)
          i += 4
        } else {
          i += 1
        }
      }
    }

    guard startOffsets.count >= 2 else {
      // Prevent unbounded growth if garbage precedes first start code.
      if startOffsets.isEmpty && buf.count > 512 * 1024 {
        buf.removeAll(keepingCapacity: false)
      }
      return []
    }

    var nalus: [Data] = []
    for idx in 0..<(startOffsets.count - 1) {
      let s = startOffsets[idx] + 4
      let e = startOffsets[idx + 1]
      if e > s {
        nalus.append(buf.subdata(in: s..<e))
      }
    }
    let lastStart = startOffsets.last!
    buf = buf.subdata(in: lastStart..<buf.count)
    return nalus
  }

  private func updateParameterSet(vps: Data? = nil, sps: Data? = nil, pps: Data? = nil) {
    let oldSession: VTDecompressionSession? = lock.withLock {
      var changed = false
      if let vps, self.vps != vps {
        self.vps = vps
        changed = true
      }
      if let sps, self.sps != sps {
        self.sps = sps
        changed = true
      }
      if let pps, self.pps != pps {
        self.pps = pps
        changed = true
      }
      guard changed, let v = self.vps, let s = self.sps, let p = self.pps else { return nil }
      return rebuildSessionLocked(vps: v, sps: s, pps: p)
    }
    if let oldSession {
      VTDecompressionSessionInvalidate(oldSession)
    }
  }

  /// Replaces the active `VTDecompressionSession` while `lock` is held, returning any previous
  /// session so the caller invalidates it OUTSIDE `lock` (avoiding AB-BA deadlock with in-flight
  /// VT decode completion callbacks).
  private func rebuildSessionLocked(
    vps: Data, sps: Data, pps: Data, forceSoftware: Bool = false
  ) -> VTDecompressionSession? {
    let oldSession = session
    session = nil
    formatDescription = nil
    sessionGeneration &+= 1

    var desc: CMVideoFormatDescription?
    let status: OSStatus = vps.withUnsafeBytes { vBuf in
      sps.withUnsafeBytes { sBuf in
        pps.withUnsafeBytes { pBuf in
          guard let vp = vBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
            let sp = sBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
            let pp = pBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
          else { return -1 }
          let ptrs: [UnsafePointer<UInt8>] = [vp, sp, pp]
          let sizes: [Int] = [vps.count, sps.count, pps.count]
          return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: 3,
            parameterSetPointers: ptrs,
            parameterSetSizes: sizes,
            nalUnitHeaderLength: 4,
            extensions: nil,
            formatDescriptionOut: &desc
          )
        }
      }
    }
    guard status == noErr, let desc else { return oldSession }

    let attrs: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
    ]
    let decoderSpec: CFDictionary? = forceSoftware
      ? (["EnableHardwareAcceleratedVideoDecoder" as CFString: kCFBooleanFalse] as CFDictionary)
      : nil
    var newSession: VTDecompressionSession?
    let sStatus = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      formatDescription: desc,
      decoderSpecification: decoderSpec,
      imageBufferAttributes: attrs as CFDictionary,
      outputCallback: nil,
      decompressionSessionOut: &newSession
    )
    if sStatus == noErr, let newSession {
      VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
      formatDescription = desc
      session = newSession
      usingSoftwareDecoder = forceSoftware
      awaitingKeyframe = true
    }
    return oldSession
  }

  private func flushVCL(_ nalus: inout [Data]) {
    guard !nalus.isEmpty else { return }
    let batch = nalus
    nalus.removeAll(keepingCapacity: true)

    let (vtSession, fmtDesc, pts, gen): (
      VTDecompressionSession?, CMVideoFormatDescription?, Int64, UInt64
    ) =
      lock.withLock {
        frameTimestamp += 1
        return (session, formatDescription, frameTimestamp, sessionGeneration)
      }
    guard let vtSession, let fmtDesc else { return }

    // Pack into HVCC 4-byte big-endian length-prefixed buffer.
    var avcc = Data()
    for nalu in batch {
      var lenBE = UInt32(nalu.count).bigEndian
      withUnsafeBytes(of: &lenBE) { avcc.append(contentsOf: $0) }
      avcc.append(nalu)
    }

    var blockBuffer: CMBlockBuffer?
    let totalLen = avcc.count
    let bStatus = avcc.withUnsafeBytes { raw -> OSStatus in
      guard let base = raw.baseAddress else { return -1 }
      var bb: CMBlockBuffer?
      let s1 = CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault,
        memoryBlock: nil,
        blockLength: totalLen,
        blockAllocator: kCFAllocatorDefault,
        customBlockSource: nil,
        offsetToData: 0,
        dataLength: totalLen,
        flags: 0,
        blockBufferOut: &bb
      )
      guard s1 == kCMBlockBufferNoErr, let bb else { return s1 }
      let s2 = CMBlockBufferReplaceDataBytes(
        with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: totalLen)
      blockBuffer = bb
      return s2
    }
    guard bStatus == kCMBlockBufferNoErr, let blockBuffer else { return }

    var sampleBuffer: CMSampleBuffer?
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 60),
      presentationTimeStamp: CMTime(value: pts, timescale: 60),
      decodeTimeStamp: .invalid
    )
    var sampleSize = totalLen
    let sbStatus = CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault,
      dataBuffer: blockBuffer,
      formatDescription: fmtDesc,
      sampleCount: 1,
      sampleTimingEntryCount: 1,
      sampleTimingArray: &timing,
      sampleSizeEntryCount: 1,
      sampleSizeArray: &sampleSize,
      sampleBufferOut: &sampleBuffer
    )
    guard sbStatus == noErr, let sampleBuffer else { return }

    var infoFlags = VTDecodeInfoFlags()
    let callStatus = VTDecompressionSessionDecodeFrame(
      vtSession,
      sampleBuffer: sampleBuffer,
      flags: [],
      infoFlagsOut: &infoFlags
    ) { [weak self] status, _, imageBuffer, _, _ in
      guard let self else { return }
      let oldSession: VTDecompressionSession? = self.lock.withLock {
        guard self.sessionGeneration == gen else { return nil }
        self.lastDecodeStatus = status
        if status == noErr, let imageBuffer {
          self.latestPixelBuffer = imageBuffer
          self.decodedFrames += 1
          self.lastDecodedInstant = .now
          return nil
        } else if (status == -17694 || status == kVTInvalidSessionErr),
          let v = self.vps, let s = self.sps, let p = self.pps, !self.usingSoftwareDecoder
        {
          // iOS suspends hardware AVD decoder in background (-17694); switch to software HEVC decoder.
          return self.rebuildSessionLocked(vps: v, sps: s, pps: p, forceSoftware: true)
        }
        return nil
      }
      if let oldSession {
        // Never synchronously invalidate a VTDecompressionSession from inside its own callback.
        let box = UncheckedSendableVTSession(session: oldSession)
        DispatchQueue.global(qos: .utility).async {
          VTDecompressionSessionInvalidate(box.session)
        }
      }
    }
    if callStatus != noErr {
      let oldSession: VTDecompressionSession? = lock.withLock {
        guard self.sessionGeneration == gen else { return nil }
        self.lastDecodeStatus = callStatus
        if (callStatus == -17694 || callStatus == kVTInvalidSessionErr),
          let v = vps, let s = sps, let p = pps, !usingSoftwareDecoder
        {
          return rebuildSessionLocked(vps: v, sps: s, pps: p, forceSoftware: true)
        }
        return nil
      }
      if let oldSession {
        VTDecompressionSessionInvalidate(oldSession)
      }
    }
  }
}
