import AVFoundation
import CoreVideo
import Foundation

/// Source frames exactly as the pipeline got them (`--record`), for `fg60 artifacts`: per frame its
/// arrival time (8 bytes, Double) and the two 4:2:0 planes without padding.
// ponytail: raw, 5.5 MB a frame. A lossless codec if recordings are ever kept in numbers.
enum Recording {
    static let frameBytes = 8 + frameW * frameH * 3 / 2

    // Writing runs on its own queue so the live path only pays for the copy (about 1 ms), not the disk.
    // ponytail: at most 8 frames (44 MB) wait; past that a frame is left out of the recording and counted.
    private static let queue = DispatchQueue(label: "fg60.record", qos: .utility)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var waiting = 0, dropped = 0, failed = false, written = 0
    /// Frames handed to the disk queue (= their index in the file) and the last 20 s of them with their arrival, for marks.
    nonisolated(unsafe) private static var queued = 0, recent: [(index: Int, arrival: Double)] = [], firstArrival = 0.0

    /// Waits until every copied frame is on disk (at quit).
    static func flush() { queue.sync {} }

    /// A new recording started at runtime (control window, R): its counters start at zero.
    static func begin() { lock.lock(); dropped = 0; failed = false; written = 0; queued = 0; recent = []; lock.unlock() }
    /// Frames on disk and frames left out (disk too slow) since `begin`, and whether writing gave up (3 failures).
    static var progress: (written: Int, dropped: Int, failed: Bool) { lock.lock(); defer { lock.unlock() }; return (written, dropped, failed) }
    /// The frames of the last `seconds` before `now` (CACurrentMediaTime, as the arrivals): first and last index in the file and
    /// their times from the recording's first frame. nil while no frame was recorded; none in that span: the last frame.
    static func window(_ seconds: Double, now: Double) -> (first: Int, last: Int, from: Double, to: Double)? {
        lock.lock(); defer { lock.unlock() }
        guard let last = recent.last else { return nil }
        let first = recent.first { $0.arrival >= now - seconds } ?? last
        return (first.index, last.index, first.arrival - firstArrival, last.arrival - firstArrival)
    }

    static func append(_ frame: CVPixelBuffer, arrival: Double, to file: FileHandle) {
        lock.lock()
        let full = waiting >= 8
        if full { dropped += 1 } else {
            waiting += 1
            if queued == 0 { firstArrival = arrival }
            recent.append((queued, arrival)); queued += 1
            while let f = recent.first, f.arrival < arrival - 20 { recent.removeFirst() }
        }
        let lost = dropped
        lock.unlock()
        if full { print("recording: disk too slow, \(lost) frames left out"); return }
        var data = Data(capacity: frameBytes)
        withUnsafeBytes(of: arrival) { data.append(contentsOf: $0) }
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(frame, plane)!.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRowOfPlane(frame, plane)
            for y in 0..<(frameH >> plane) { data.append(base + y * row, count: frameW) }
        }
        CVPixelBufferUnlockBaseAddress(frame, .readOnly)
        queue.async {
            // A failing disk (USB drive, I/O error) must not take the live picture down: cut back to the last whole frame,
            // retry, and after 3 failures stop recording and keep running.
            var ok = false
            if !failed {
                let good = (try? file.offset()) ?? 0
                for attempt in 1...3 {
                    do { try file.write(contentsOf: data); ok = true; break } catch {
                        try? file.truncate(atOffset: good)
                        print("recording: write failed (\(error.localizedDescription)), attempt \(attempt) of 3")
                        if attempt == 3 { failed = true; print("recording: stopped, \(good / UInt64(frameBytes)) frames are on disk; the picture goes on") }
                        else { Thread.sleep(forTimeInterval: 0.2) }
                    }
                }
            }
            lock.lock(); waiting -= 1; if ok { written += 1 }; lock.unlock()
        }
    }

    private static let pool = makePool(width: frameW, height: frameH)

    static func count(_ file: FileHandle) -> Int { Int(file.seekToEndOfFile()) / frameBytes }

    /// Only the arrival time of frame `index` (8 bytes instead of 5.5 MB).
    static func arrival(_ index: Int, from file: FileHandle) -> Double {
        file.seek(toFileOffset: UInt64(index * frameBytes))
        return file.readData(ofLength: 8).withUnsafeBytes { $0.loadUnaligned(as: Double.self) }
    }

    static func read(_ index: Int, from file: FileHandle) -> (arrival: Double, frame: CVPixelBuffer) {
        file.seek(toFileOffset: UInt64(index * frameBytes))
        let data = file.readData(ofLength: frameBytes), frame = newBuffer(pool)
        CVPixelBufferLockBaseAddress(frame, [])
        data.withUnsafeBytes { src in
            var offset = 8
            for plane in 0..<2 {
                let base = CVPixelBufferGetBaseAddressOfPlane(frame, plane)!, row = CVPixelBufferGetBytesPerRowOfPlane(frame, plane)
                for y in 0..<(frameH >> plane) { memcpy(base + y * row, src.baseAddress! + offset, frameW); offset += frameW }
            }
        }
        CVPixelBufferUnlockBaseAddress(frame, [])
        return (data.withUnsafeBytes { $0.loadUnaligned(as: Double.self) }, frame)
    }
}

/// What fg60 shows, as a ProRes 422 movie at full size without the performance display (`--record-output`):
/// one movie frame per output frame, stamped with the time it was made for. Next to it `<file>.txt`, one
/// line per movie frame: that time, t (position between the two source frames, above 1 = predicted past
/// the newer one, -1 = the newer one as it is), the arrival times of the two source frames, and whether
/// the motion was the previous pair's (shown before the new pair's own is ready).
// ponytail: ProRes, about 100 MB/s at 90 fps; HEVC if recordings get long.
final class OutputRecorder {
    private let writer: AVAssetWriter, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let queue = DispatchQueue(label: "fg60.record")
    private let log: FileHandle
    private var started = false, dropped = 0

    init(path: String) throws {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes422, AVVideoWidthKey: frameW, AVVideoHeightKey: frameH])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: frameW,
            kCVPixelBufferHeightKey as String: frameH, kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Fail("cannot write \(path)") }
        FileManager.default.createFile(atPath: path + ".txt", contents: nil)
        log = FileHandle(forWritingAtPath: path + ".txt")!
    }

    /// A buffer to draw the next output frame into, nil while the encoder is behind.
    func buffer() -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }

    func append(_ frame: CVPixelBuffer, time: Double, info: String) {
        queue.async { [self] in
            if !started { writer.startSession(atSourceTime: CMTime(seconds: time, preferredTimescale: 90000)); started = true }
            guard input.isReadyForMoreMediaData, adaptor.append(frame, withPresentationTime: CMTime(seconds: time, preferredTimescale: 90000)) else { dropped += 1; return }
            log.write((String(format: "%.6f ", time) + info + "\n").data(using: .utf8)!)
        }
    }

    /// Blocks until the movie is complete.
    func finish() {
        let done = DispatchSemaphore(value: 0)
        queue.sync {
            input.markAsFinished()
            writer.finishWriting { done.signal() }
        }
        done.wait()
        print("Output recording: \(writer.status == .completed ? "done" : "failed: \(writer.error?.localizedDescription ?? "?")"), \(dropped) frames dropped")
    }
}
