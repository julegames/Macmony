import Darwin
import Dispatch
import Foundation

/// Direct binary input channel over QEMU's dedicated virtserialport Unix socket (`{work}/inp`).
/// Bypasses Python/stdin/ctl text serialization for pointer, scroll, gesture, key, and vsync sync.
final class InputChannel {
    private static let packetMagic: UInt32 = 0x4D494E50 // "MINP"
    private static let packetSize = 24
    private static let maxPending = 256

    private struct Packet {
        var type: UInt16
        var code: UInt16
        var a: Int32
        var b: Int32
        var flags: UInt32
        var seq: UInt32
    }

    private let fallback: (String) -> Void
    private let queue = DispatchQueue(label: "macmony.input", qos: .userInteractive)
    private var fd: Int32 = -1
    private var writeSource: DispatchSourceWrite?
    private var generation: UInt64 = 0
    private var seq: UInt32 = 0
    private var pending: [Packet] = []
    private var partialOffset = 0

    // Sub-pixel remainders used only when falling back to legacy text control pipe.
    private var fallbackMouseX: Int32 = 0
    private var fallbackMouseY: Int32 = 0
    private var fallbackScrollX: Double = 0
    private var fallbackScrollY: Double = 0

    init(fallback: @escaping (String) -> Void) {
        self.fallback = fallback
    }

    deinit {
        closeSync()
    }

    func connect(socketPath: String) {
        guard !socketPath.isEmpty, !socketPath.contains("..") else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            let gen = self.generation
            self.closeLocked()
            self.attemptConnectLocked(path: socketPath, gen: gen, triesLeft: 12)
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            self.closeLocked()
        }
    }

    func sendMouse(action: Int32, dx: Int32, dy: Int32, flags: UInt32 = 0) {
        let code = UInt16(truncatingIfNeeded: max(0, action))
        queue.async { [weak self] in
            guard let self else { return }
            if self.fd >= 0 {
                self.enqueueLocked(type: 1, code: code, a: dx, b: dy, flags: flags)
            } else {
                self.fallbackMouseLocked(action: action, dx: dx, dy: dy, flags: flags)
            }
        }
    }

    func sendButton(button: UInt16, down: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.fd >= 0 {
                self.enqueueLocked(type: 2, code: button, a: 0, b: 0, flags: down ? 1 : 0)
            } else {
                self.emitFallback("mouse 1 \(button) \(down ? 1 : 0)")
            }
        }
    }

    func sendWheel(dx: Int32, dy: Int32) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.fd >= 0 {
                self.enqueueLocked(type: 3, code: 0, a: dx, b: dy, flags: 0)
            } else {
                self.emitFallback("mouse 2 \(dy) \(dx)")
            }
        }
    }

    func sendKey(code: UInt16, down: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.fd >= 0 {
                self.enqueueLocked(type: 4, code: code, a: 0, b: 0, flags: down ? 1 : 0)
            } else {
                self.emitFallback("key \(code) \(down ? 1 : 0)")
            }
        }
    }

    func sendTouchpadScroll(dx256: Int32, dy256: Int32, phase: UInt32) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.fd >= 0 {
                self.enqueueLocked(type: 5, code: 0, a: dx256, b: dy256, flags: phase)
            } else {
                self.fallbackScrollLocked(dx256: dx256, dy256: dy256, phase: phase)
            }
        }
    }

    func sendTouchpadPinch(scaleDelta10k: Int32, rotDeg1k: Int32, phase: UInt32) {
        queue.async { [weak self] in
            guard let self, self.fd >= 0 else { return }
            self.enqueueLocked(type: 6, code: 0, a: scaleDelta10k, b: rotDeg1k, flags: phase)
        }
    }

    func sendTouchpadSwipe(fingers: UInt16, dx256: Int32, dy256: Int32, phase: UInt32) {
        queue.async { [weak self] in
            guard let self, self.fd >= 0 else { return }
            self.enqueueLocked(type: 7, code: fingers, a: dx256, b: dy256, flags: phase)
        }
    }

    func sendVsyncPhase(phaseNs: UInt32, periodNs: UInt32) {
        queue.async { [weak self] in
            guard let self, self.fd >= 0 else { return }
            self.enqueueLocked(
                type: 8,
                code: 0,
                a: Int32(bitPattern: phaseNs),
                b: Int32(bitPattern: periodNs),
                flags: 0
            )
        }
    }

    // MARK: - Connection & non-blocking stream I/O (serial queue only)

    private func attemptConnectLocked(path: String, gen: UInt64, triesLeft: Int) {
        guard generation == gen else { return }
        if let opened = try? openLocalSocket(path) {
            var flag: Int32 = 1
            setsockopt(opened, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size))
            var bufSize: Int32 = 65536
            setsockopt(opened, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
            let cur = fcntl(opened, F_GETFL, 0)
            if cur >= 0 {
                _ = fcntl(opened, F_SETFL, cur | O_NONBLOCK)
            }
            fd = opened
            pending.removeAll(keepingCapacity: true)
            partialOffset = 0
            fallbackMouseX = 0
            fallbackMouseY = 0
            fallbackScrollX = 0
            fallbackScrollY = 0
            return
        }
        guard triesLeft > 0 else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
            self?.attemptConnectLocked(path: path, gen: gen, triesLeft: triesLeft - 1)
        }
    }

    private func closeLocked() {
        if let src = writeSource {
            writeSource = nil
            src.cancel()
        }
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        pending.removeAll(keepingCapacity: false)
        partialOffset = 0
    }

    private func closeSync() {
        if let src = writeSource {
            writeSource = nil
            src.cancel()
        }
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    private static func satAdd(_ lhs: Int32, _ rhs: Int32) -> Int32 {
        let sum = Int64(lhs) + Int64(rhs)
        if sum > Int64(Int32.max) { return Int32.max }
        if sum < Int64(Int32.min) { return Int32.min }
        return Int32(sum)
    }

    private func enqueueLocked(type: UInt16, code: UInt16, a: Int32, b: Int32, flags: UInt32) {
        guard fd >= 0 else { return }
        seq &+= 1
        let pkt = Packet(type: type, code: code, a: a, b: b, flags: flags, seq: seq)
        let firstMutable = partialOffset > 0 ? 1 : 0

        if type == 8 {
            // Vsync phase is advisory; never let it queue up behind real input.
            if pending.count >= 8 { return }
            if let idx = pending[firstMutable...].lastIndex(where: { $0.type == 8 }) {
                pending[idx] = pkt
                flushLocked()
                return
            }
        } else if type == 1 && code == 0, pending.count > firstMutable {
            let last = pending.count - 1
            if pending[last].type == 1 && pending[last].code == 0 {
                pending[last].a = Self.satAdd(pending[last].a, a)
                pending[last].b = Self.satAdd(pending[last].b, b)
                pending[last].flags |= flags
                pending[last].seq = pkt.seq
                flushLocked()
                return
            }
        } else if type == 5 && (flags & 7) == 2, pending.count > firstMutable {
            let last = pending.count - 1
            if pending[last].type == 5 && pending[last].flags == flags {
                pending[last].a = Self.satAdd(pending[last].a, a)
                pending[last].b = Self.satAdd(pending[last].b, b)
                pending[last].seq = pkt.seq
                flushLocked()
                return
            }
        }

        if pending.count >= Self.maxPending {
            if let vsyncIdx = pending[firstMutable...].firstIndex(where: { $0.type == 8 }) {
                pending.remove(at: vsyncIdx)
            } else if type == 1 && code == 0 {
                return
            }
        }
        pending.append(pkt)
        flushLocked()
    }

    private static func pack(_ p: Packet, into dst: UnsafeMutableRawPointer) {
        dst.storeBytes(of: packetMagic.littleEndian, toByteOffset: 0, as: UInt32.self)
        dst.storeBytes(of: p.type.littleEndian, toByteOffset: 4, as: UInt16.self)
        dst.storeBytes(of: p.code.littleEndian, toByteOffset: 6, as: UInt16.self)
        dst.storeBytes(of: p.a.littleEndian, toByteOffset: 8, as: Int32.self)
        dst.storeBytes(of: p.b.littleEndian, toByteOffset: 12, as: Int32.self)
        dst.storeBytes(of: p.flags.littleEndian, toByteOffset: 16, as: UInt32.self)
        dst.storeBytes(of: p.seq.littleEndian, toByteOffset: 20, as: UInt32.self)
    }

    private func flushLocked() {
        guard fd >= 0 else { return }
        var staging = [UInt8](repeating: 0, count: Self.packetSize * 16)
        while !pending.isEmpty {
            let count = min(pending.count, 16)
            let totalBytes = count * Self.packetSize - partialOffset
            staging.withUnsafeMutableBytes { raw in
                let base = raw.baseAddress!
                for i in 0..<count {
                    Self.pack(pending[i], into: base.advanced(by: i * Self.packetSize))
                }
                let start = base.advanced(by: partialOffset)
                while true {
                    let written = Darwin.send(fd, start, totalBytes, 0)
                    if written > 0 {
                        let consumed = partialOffset + written
                        let fullPackets = consumed / Self.packetSize
                        partialOffset = consumed % Self.packetSize
                        if fullPackets > 0 {
                            pending.removeFirst(fullPackets)
                        }
                        break
                    }
                    if written < 0 && errno == EINTR { continue }
                    if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        armWriteSourceLocked()
                        return
                    }
                    // Peer closed or broken pipe; close socket and fall back cleanly.
                    closeLocked()
                    return
                }
            }
            if fd < 0 { return }
        }
        if let src = writeSource {
            writeSource = nil
            src.cancel()
        }
    }

    private func armWriteSourceLocked() {
        guard writeSource == nil, fd >= 0 else { return }
        let src = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            self?.flushLocked()
        }
        writeSource = src
        src.resume()
    }

    // MARK: - Legacy control pipe fallback

    private func emitFallback(_ cmd: String) {
        DispatchQueue.main.async { [fallback] in
            fallback(cmd)
        }
    }

    private func fallbackMouseLocked(action: Int32, dx: Int32, dy: Int32, flags: UInt32) {
        if action == 3 {
            fallbackMouseX = 0
            fallbackMouseY = 0
            emitFallback("mouse 3 \(dx) \(dy)")
            return
        }
        guard action == 0 else { return }
        fallbackMouseX = Self.satAdd(fallbackMouseX, dx)
        fallbackMouseY = Self.satAdd(fallbackMouseY, dy)
        var px = (fallbackMouseX >= 0 ? (fallbackMouseX + 128) : (fallbackMouseX - 128)) / 256
        var py = (fallbackMouseY >= 0 ? (fallbackMouseY + 128) : (fallbackMouseY - 128)) / 256
        fallbackMouseX -= px * 256
        fallbackMouseY -= py * 256
        if (flags & 1) != 0 && dx != 0 {
            fallbackMouseX = 0
            px += dx < 0 ? -64 : 64
        }
        if (flags & 2) != 0 && dy != 0 {
            fallbackMouseY = 0
            py += dy < 0 ? -64 : 64
        }
        if px != 0 || py != 0 {
            emitFallback("mouse 0 \(px) \(py)")
        }
    }

    private func fallbackScrollLocked(dx256: Int32, dy256: Int32, phase: UInt32) {
        let p = phase & 7
        if p == 3 || p == 4 {
            fallbackScrollX = 0
            fallbackScrollY = 0
            return
        }
        let scale = 1.9 / 256.0
        fallbackScrollX -= Double(dx256) * scale
        fallbackScrollY += Double(dy256) * scale
        let sx = Int(max(-2400, min(2400, fallbackScrollX.rounded(.towardZero))))
        let sy = Int(max(-2400, min(2400, fallbackScrollY.rounded(.towardZero))))
        fallbackScrollX -= Double(sx)
        fallbackScrollY -= Double(sy)
        if sx != 0 || sy != 0 {
            emitFallback("mouse 2 \(sy) \(sx)")
        }
    }
}
