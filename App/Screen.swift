import AppKit
import CoreVideo
import Darwin
import Foundation
import Metal
import QuartzCore
import SwiftUI
import os

// MARK: - Contract A Wire Protocol (48-byte ShmMsg, 8-byte ShmAck)

private enum ShmMsgKind: UInt32 {
    case ringInit = 1
    case ringFrame = 2
    case blobAdd = 3
    case blobFrame = 4
    case blobDel = 5
}

private enum ShmAckKind: UInt32 {
    case ringRelease = 1
    case blobRelease = 2
}

private struct ShmMsg {
    let kind: UInt32
    let id: UInt32
    let width: UInt32
    let height: UInt32
    let stride: UInt32
    let offset: UInt32
    let format: UInt32    // 0 = RGBA/RGBX (.rgba8Unorm), 1 = BGRA/BGRX (.bgra8Unorm)
    let dirtyTop: UInt32
    let dirtyBot: UInt32
    let flags: UInt32     // bit 0 = has_fd (1 fd in SCM_RIGHTS)
    let size: UInt64

    static let byteCount = 48

    init(bytes: UnsafeRawPointer) {
        kind = bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
        id = bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
        width = bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
        height = bytes.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian
        stride = bytes.loadUnaligned(fromByteOffset: 16, as: UInt32.self).littleEndian
        offset = bytes.loadUnaligned(fromByteOffset: 20, as: UInt32.self).littleEndian
        format = bytes.loadUnaligned(fromByteOffset: 24, as: UInt32.self).littleEndian
        dirtyTop = bytes.loadUnaligned(fromByteOffset: 28, as: UInt32.self).littleEndian
        dirtyBot = bytes.loadUnaligned(fromByteOffset: 32, as: UInt32.self).littleEndian
        flags = bytes.loadUnaligned(fromByteOffset: 36, as: UInt32.self).littleEndian
        size = bytes.loadUnaligned(fromByteOffset: 40, as: UInt64.self).littleEndian
    }
}

private final class ShmConnection {
    private let lock = OSAllocatedUnfairLock(initialState: Int32(-1))

    init(fd: Int32) {
        lock.withLock { $0 = fd }
    }

    deinit {
        close()
    }

    func close() {
        let old = lock.withLock { fd -> Int32 in
            let current = fd
            fd = -1
            return current
        }
        if old >= 0 {
            Darwin.shutdown(old, SHUT_RDWR)
            Darwin.close(old)
        }
    }

    func shutdownRead() {
        let current = lock.withLock { $0 }
        if current >= 0 {
            Darwin.shutdown(current, SHUT_RDWR)
        }
    }

    func sendAck(kind: UInt32, id: UInt32) {
        let ackKind = kind.littleEndian
        let ackId = id.littleEndian
        lock.withLock { fd in
            guard fd >= 0 else { return }
            var packet: (UInt32, UInt32) = (ackKind, ackId)
            withUnsafeBytes(of: &packet) { raw in
                var sent = 0
                while sent < raw.count {
                    let n = Darwin.send(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { return }
                    sent += n
                }
            }
        }
    }

    /// Reads one 48-byte ShmMsg and at most one SCM_RIGHTS file descriptor.
    func recvMsg() throws -> (ShmMsg, Int32) {
        let fd = lock.withLock { $0 }
        guard fd >= 0 else { throw ScreenError.disconnected }

        var payload = [UInt8](repeating: 0, count: ShmMsg.byteCount)
        var control = [UInt8](repeating: 0, count: 64)
        var got = 0
        var receivedFd: Int32 = -1

        do {
            while got < ShmMsg.byteCount {
                let remaining = ShmMsg.byteCount - got
                let n: Int = payload.withUnsafeMutableBytes { pRaw in
                    control.withUnsafeMutableBytes { cRaw in
                        var iov = iovec(
                            iov_base: pRaw.baseAddress!.advanced(by: got),
                            iov_len: remaining
                        )
                        var header = msghdr()
                        header.msg_iov = withUnsafeMutablePointer(to: &iov) { $0 }
                        header.msg_iovlen = 1
                        header.msg_control = cRaw.baseAddress
                        header.msg_controllen = socklen_t(cRaw.count)

                        let r = Darwin.recvmsg(fd, &header, 0)
                        if r > 0 && header.msg_controllen >= 12 {
                            // On Darwin arm64/x86_64: sizeof(cmsghdr) == 12, CMSG_DATA offset == 12,
                            // and CMSG_ALIGN is 4-byte aligned.
                            var offset = 0
                            let total = Int(header.msg_controllen)
                            while offset + 12 <= total {
                                let cmsgLen = Int(cRaw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                                let cmsgLevel = cRaw.loadUnaligned(fromByteOffset: offset + 4, as: Int32.self)
                                let cmsgType = cRaw.loadUnaligned(fromByteOffset: offset + 8, as: Int32.self)
                                guard cmsgLen >= 12, offset + cmsgLen <= total else { break }
                                if cmsgLevel == SOL_SOCKET && cmsgType == SCM_RIGHTS {
                                    let dataBytes = cmsgLen - 12
                                    let fdCount = dataBytes / MemoryLayout<Int32>.size
                                    for i in 0..<fdCount {
                                        let incoming = cRaw.loadUnaligned(
                                            fromByteOffset: offset + 12 + i * 4,
                                            as: Int32.self
                                        )
                                        if incoming >= 0 {
                                            _ = Darwin.fcntl(incoming, F_SETFD, FD_CLOEXEC)
                                            if receivedFd < 0 {
                                                receivedFd = incoming
                                            } else {
                                                Darwin.close(incoming)
                                            }
                                        }
                                    }
                                }
                                offset += (cmsgLen + 3) & ~3
                            }
                        }
                        return r
                    }
                }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw ScreenError.disconnected }
                got += n
            }
        } catch {
            if receivedFd >= 0 { Darwin.close(receivedFd) }
            throw error
        }

        let msg = payload.withUnsafeBytes { ShmMsg(bytes: $0.baseAddress!) }
        return (msg, receivedFd)
    }
}

// MARK: - Zero-Copy Shared Memory Mapping & Frame Lifetime

final class ShmMapping {
    let pointer: UnsafeMutableRawPointer
    let mappedLength: Int
    let logicalSize: Int
    let metalBuffer: MTLBuffer?

    private struct TextureKey: Hashable {
        let width: Int
        let height: Int
        let stride: Int
        let offset: Int
        let format: UInt32
    }

    private struct State {
        var deleted = false
        var textures: [TextureKey: MTLTexture] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init?(fd: Int32, size: Int, device: MTLDevice?) {
        guard size > 0, size <= 512 * 1024 * 1024 else { return nil }
        let page = max(4096, Int(sysconf(_SC_PAGESIZE)))
        let aligned = ((size + page - 1) / page) * page
        let mem = mmap(nil, aligned, PROT_READ, MAP_SHARED, fd, 0)
        guard let mem, mem != MAP_FAILED else { return nil }
        self.pointer = mem
        self.mappedLength = aligned
        self.logicalSize = size
        self.metalBuffer = device?.makeBuffer(
            bytesNoCopy: mem,
            length: aligned,
            options: .storageModeShared,
            deallocator: nil
        )
    }

    deinit {
        state.withLock { $0.textures.removeAll() }
        munmap(pointer, mappedLength)
    }

    var isDeleted: Bool {
        state.withLock { $0.deleted }
    }

    func markDeleted() {
        state.withLock { $0.deleted = true }
    }

    func texture(width: Int, height: Int, stride: Int, offset: Int, format: UInt32, device: MTLDevice) -> MTLTexture? {
        guard width > 0, height > 0, stride >= width * 4, offset >= 0 else { return nil }
        let needed = offset + stride * height
        guard needed <= mappedLength else { return nil }

        let key = TextureKey(width: width, height: height, stride: stride, offset: offset, format: format)
        if let cached = state.withLock({ $0.textures[key] }) {
            return cached
        }

        let pixelFormat: MTLPixelFormat = (format == 1) ? .bgra8Unorm : .rgba8Unorm
        let minAlign = device.minimumLinearTextureAlignment(for: pixelFormat)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.storageMode = .shared
        desc.usage = [.shaderRead]

        if let buf = metalBuffer, stride % minAlign == 0, offset % minAlign == 0,
           let zeroCopy = buf.makeTexture(descriptor: desc, offset: offset, bytesPerRow: stride) {
            state.withLock { s in
                if s.textures.count >= 16 { s.textures.removeAll() }
                s.textures[key] = zeroCopy
            }
            return zeroCopy
        }

        // Defensive fallback if stride or offset is not aligned to Metal's linear texture alignment.
        guard let staging = device.makeTexture(descriptor: desc) else { return nil }
        staging.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pointer.advanced(by: offset),
            bytesPerRow: stride
        )
        return staging
    }
}

fileprivate final class FrameLease {
    private let connection: ShmConnection
    private let ackKind: UInt32
    private let ackId: UInt32

    init(connection: ShmConnection, ackKind: UInt32, ackId: UInt32) {
        self.connection = connection
        self.ackKind = ackKind
        self.ackId = ackId
    }

    deinit {
        connection.sendAck(kind: ackKind, id: ackId)
    }
}

fileprivate final class PrivateTexturePool: @unchecked Sendable {
    private struct State {
        var width = 0
        var height = 0
        var free: [MTLTexture] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func acquire(width: Int, height: Int, device: MTLDevice) -> MTLTexture? {
        let reused: MTLTexture? = state.withLock { s in
            if s.width != width || s.height != height {
                s.width = width
                s.height = height
                s.free.removeAll()
            }
            return s.free.popLast()
        }
        if let reused { return reused }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.storageMode = .private
        desc.usage = [.renderTarget, .shaderRead]
        return device.makeTexture(descriptor: desc)
    }

    func recycle(_ texture: MTLTexture) {
        state.withLock { s in
            if texture.width == s.width && texture.height == s.height && s.free.count < 4 {
                s.free.append(texture)
            }
        }
    }

    func reset() {
        state.withLock { s in
            s.free.removeAll()
        }
    }
}

fileprivate final class CapturedTexture: @unchecked Sendable {
    let texture: MTLTexture
    private let pool: PrivateTexturePool

    init(texture: MTLTexture, pool: PrivateTexturePool) {
        self.texture = texture
        self.pool = pool
    }

    deinit {
        pool.recycle(texture)
    }
}

fileprivate enum FramePayload {
    case captured(CapturedTexture)
    case shm(mapping: ShmMapping, width: Int, height: Int, stride: Int, offset: Int, format: UInt32)
    case cgImage(CGImage)

    var isValid: Bool {
        switch self {
        case .captured: return true
        case .shm(let mapping, _, _, _, _, _): return !mapping.isDeleted
        case .cgImage: return true
        }
    }
}

fileprivate final class FrameEnvelope {
    let payload: FramePayload
    let sequence: UInt64
    private let lease: FrameLease?

    init(payload: FramePayload, sequence: UInt64, lease: FrameLease?) {
        self.payload = payload
        self.sequence = sequence
        self.lease = lease
    }

    func snapshotWithoutLease() -> FrameEnvelope {
        FrameEnvelope(payload: payload, sequence: sequence, lease: nil)
    }
}

// MARK: - ScreenFeed (Latest-Frame Mailbox Hub)

/// Distributes frames directly from background readers to attached MetalScreenViews
/// without bouncing through SwiftUI or DispatchQueue.main.
public final class ScreenFeed {
    private struct WeakRenderer {
        weak var renderer: MetalRenderer?
    }

    private struct State {
        var renderers: [WeakRenderer] = []
        var lastSnapshot: FrameEnvelope?
        var nextSequence: UInt64 = 1
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    fileprivate func publish(payload: FramePayload, lease: FrameLease?) {
        let targets: [MetalRenderer] = state.withLock { s in
            let seq = s.nextSequence
            s.nextSequence &+= 1
            let envelope = FrameEnvelope(payload: payload, sequence: seq, lease: lease)
            s.lastSnapshot = envelope.snapshotWithoutLease()
            s.renderers.removeAll { $0.renderer == nil }
            let live = s.renderers.compactMap { $0.renderer }
            for renderer in live {
                renderer.enqueueFrame(envelope)
            }
            return live
        }
        // If no renderer is attached, `envelope` drops here and FrameLease.deinit
        // immediately releases the slot/blob back to QEMU so it never stalls.
        for renderer in targets {
            renderer.boostForFrameArrival()
        }
    }

    public func show(_ picture: Any?) {
        guard let picture else {
            clear()
            return
        }
        let cf = picture as CFTypeRef
        if CFGetTypeID(cf) == CGImage.typeID {
            let image = unsafeBitCast(cf, to: CGImage.self)
            publish(payload: .cgImage(image), lease: nil)
        }
    }

    public func clear() {
        let live: [MetalRenderer] = state.withLock { s in
            s.lastSnapshot = nil
            s.renderers.removeAll { $0.renderer == nil }
            return s.renderers.compactMap { $0.renderer }
        }
        for renderer in live {
            renderer.clearFrame()
        }
    }

    fileprivate func attach(_ renderer: MetalRenderer) {
        let snapshot: FrameEnvelope? = state.withLock { s in
            s.renderers.removeAll { $0.renderer == nil || $0.renderer === renderer }
            s.renderers.append(WeakRenderer(renderer: renderer))
            if let snap = s.lastSnapshot, snap.payload.isValid {
                return snap
            }
            return nil
        }
        if let snapshot {
            renderer.enqueueFrame(snapshot)
            renderer.boostForFrameArrival()
        }
    }

    fileprivate func detach(_ renderer: MetalRenderer) {
        state.withLock { s in
            s.renderers.removeAll { $0.renderer == nil || $0.renderer === renderer }
        }
    }
}

// MARK: - Metal Renderer Resources (Shared Across Views)

private final class MetalPresenterResources {
    static let shared = MetalPresenterResources()

    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let pipeline: MTLRenderPipelineState?
    let samplerNearest: MTLSamplerState?
    let samplerLinear: MTLSamplerState?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut macmony_vs(uint id [[vertex_id]]) {
        float2 p = float2((id << 1) & 2, id & 2);
        VertexOut out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }

    fragment half4 macmony_fs(VertexOut in [[stage_in]],
                              texture2d<half> tex [[texture(0)]],
                              sampler samp [[sampler(0)]]) {
        half4 c = tex.sample(samp, in.uv);
        return half4(c.rgb, 1.0h);
    }
    """

    private init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()

        guard let dev,
              let library = try? dev.makeLibrary(source: Self.shaderSource, options: nil),
              let vs = library.makeFunction(name: "macmony_vs"),
              let fs = library.makeFunction(name: "macmony_fs") else {
            self.pipeline = nil
            self.samplerNearest = nil
            self.samplerLinear = nil
            return
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vs
        desc.fragmentFunction = fs
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.pipeline = try? dev.makeRenderPipelineState(descriptor: desc)

        let nearDesc = MTLSamplerDescriptor()
        nearDesc.minFilter = .nearest
        nearDesc.magFilter = .nearest
        nearDesc.mipFilter = .notMipmapped
        nearDesc.sAddressMode = .clampToEdge
        nearDesc.tAddressMode = .clampToEdge
        self.samplerNearest = dev.makeSamplerState(descriptor: nearDesc)

        let linDesc = MTLSamplerDescriptor()
        linDesc.minFilter = .linear
        linDesc.magFilter = .linear
        linDesc.mipFilter = .notMipmapped
        linDesc.sAddressMode = .clampToEdge
        linDesc.tAddressMode = .clampToEdge
        self.samplerLinear = dev.makeSamplerState(descriptor: linDesc)
    }
}

// MARK: - DisplayLink Weak Target & Nonisolated Metal Render Engine

@available(macOS 14.0, *)
private final class DisplayLinkProxy: NSObject {
    weak var renderer: MetalRenderer?

    init(renderer: MetalRenderer) {
        self.renderer = renderer
    }

    @objc func step(_ link: CADisplayLink) {
        renderer?.displayLinkTick(
            targetTimestamp: link.targetTimestamp,
            duration: link.duration
        )
    }
}

fileprivate struct SendableBox<T>: @unchecked Sendable {
    let value: T
}

fileprivate final class MetalRenderer: @unchecked Sendable {
    let metalLayer: CAMetalLayer

    private struct State {
        var pending: FrameEnvelope?
        var lastRendered: FrameEnvelope?
        var needsClear = false
        var needsRedraw = false
        var drawableWidth = 1
        var drawableHeight = 1
        var maxFPS: Double = 120.0
        var minRefreshNs: UInt64 = 8_333_333
        var boostUntil: CFTimeInterval = 0
        var highRateApplied = false
        var lastVsyncEmit: CFTimeInterval = 0
        var onVsyncPhase: ((UInt64, UInt64) -> Void)?
        var generation: UInt64 = 0
        var running = false
        var renderRunLoop: CFRunLoop?
        var caDisplayLink: AnyObject?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private var cvDisplayLink: CVDisplayLink?
    private var cgUploadTexture: MTLTexture?
    private var cgUploadSize = (0, 0)

    init(layer: CAMetalLayer) {
        self.metalLayer = layer
    }

    deinit {
        stopDisplayLink()
    }

    var onVsyncPhase: ((UInt64, UInt64) -> Void)? {
        get { state.withLock { $0.onVsyncPhase } }
        set { state.withLock { $0.onVsyncPhase = newValue } }
    }

    var isRunning: Bool {
        state.withLock { $0.running }
    }

    func updateMetrics(width: Int, height: Int, maxFPS: Double, minRefreshNs: UInt64) {
        state.withLock { s in
            let changed = (s.drawableWidth != width || s.drawableHeight != height)
            s.drawableWidth = width
            s.drawableHeight = height
            s.maxFPS = maxFPS
            s.minRefreshNs = max(1_000_000, minRefreshNs)
            if changed { s.needsRedraw = true }
        }
    }

    func notifyUserInteraction() {
        extendHighRateBoost(duration: 1.5)
    }

    func boostForFrameArrival() {
        extendHighRateBoost(duration: 0.5)
    }

    private func extendHighRateBoost(duration: CFTimeInterval) {
        let now = CACurrentMediaTime()
        let (shouldWake, runLoop): (Bool, CFRunLoop?) = state.withLock { s in
            let target = now + duration
            if target > s.boostUntil { s.boostUntil = target }
            if !s.highRateApplied, s.running, let rl = s.renderRunLoop {
                return (true, rl)
            }
            return (false, nil)
        }
        if shouldWake, let runLoop {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
                if #available(macOS 14.0, *) {
                    self?.applyPreferredFrameRateOnRenderThread(now: CACurrentMediaTime())
                }
            }
            CFRunLoopWakeUp(runLoop)
        }
    }

    func enqueueFrame(_ envelope: FrameEnvelope) {
        // Replaces any unrendered mailbox frame immediately (its FrameLease.deinit
        // releases the superseded slot/blob back to QEMU with zero wait).
        state.withLock { s in
            s.pending = envelope
            s.needsClear = false
        }
    }

    func clearFrame() {
        state.withLock { s in
            s.pending = nil
            s.lastRendered = nil
            s.needsClear = true
        }
    }

    func dropPending() {
        state.withLock { s in
            s.pending = nil
            s.lastRendered = nil
        }
    }

    @available(macOS 14.0, *)
    @MainActor
    func startCADisplayLink(for view: NSView) {
        stopDisplayLink()
        let proxy = DisplayLinkProxy(renderer: self)
        let link = view.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.step(_:)))
        let maxFPS = Float(state.withLock { $0.maxFPS })
        link.preferredFrameRateRange = CAFrameRateRange(minimum: maxFPS, maximum: maxFPS, preferred: maxFPS)

        let boxedLink = SendableBox(value: link)
        let ready = DispatchSemaphore(value: 0)
        let myGen: UInt64 = state.withLock { s in
            s.generation &+= 1
            s.running = true
            s.caDisplayLink = boxedLink.value
            s.boostUntil = max(s.boostUntil, CACurrentMediaTime() + 1.5)
            s.highRateApplied = true
            return s.generation
        }

        let thread = Thread { [weak self] in
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
            let rl = CFRunLoopGetCurrent()!
            let activeLink = boxedLink.value
            self?.state.withLock { s in
                if s.generation == myGen {
                    s.renderRunLoop = rl
                }
            }
            activeLink.add(to: .current, forMode: .common)
            ready.signal()

            while true {
                let keepGoing = self?.state.withLock { $0.running && $0.generation == myGen } ?? false
                if !keepGoing { break }
                CFRunLoopRunInMode(.defaultMode, 0.25, true)
            }

            activeLink.invalidate()
            self?.state.withLock { s in
                if s.renderRunLoop === rl { s.renderRunLoop = nil }
                if s.caDisplayLink === activeLink { s.caDisplayLink = nil }
            }
        }
        thread.name = "org.macmony.displaylink"
        thread.qualityOfService = .userInteractive
        thread.start()
        _ = ready.wait(timeout: .now() + 0.5)
    }

    func startCVDisplayLink(displayID: CGDirectDisplayID) {
        stopDisplayLink()
        var link: CVDisplayLink?
        guard CVDisplayLinkCreateWithCGDisplay(displayID, &link) == kCVReturnSuccess, let cv = link else { return }
        state.withLock { $0.running = true }
        let unmanaged = Unmanaged.passUnretained(self).toOpaque()
        CVDisplayLinkSetOutputCallback(cv, { _, _, inOutputTime, _, _, ctx -> CVReturn in
            guard let ctx else { return kCVReturnSuccess }
            let renderer = Unmanaged<MetalRenderer>.fromOpaque(ctx).takeUnretainedValue()
            let periodNs: UInt64
            if inOutputTime.pointee.videoRefreshPeriod > 0 && inOutputTime.pointee.videoTimeScale > 0 {
                periodNs = UInt64(Double(inOutputTime.pointee.videoRefreshPeriod) / Double(inOutputTime.pointee.videoTimeScale) * 1e9)
            } else {
                periodNs = 16_666_667
            }
            let now = CACurrentMediaTime()
            let targetSec = Double(inOutputTime.pointee.hostTime) / 1e9
            let dur = Double(periodNs) / 1e9
            renderer.renderTick(targetTimestamp: targetSec > now ? targetSec : now + dur, duration: dur)
            return kCVReturnSuccess
        }, unmanaged)
        CVDisplayLinkStart(cv)
        cvDisplayLink = cv
    }

    func stopDisplayLink() {
        let rl: CFRunLoop? = state.withLock { s in
            s.generation &+= 1
            s.running = false
            return s.renderRunLoop
        }
        if let rl {
            CFRunLoopStop(rl)
            CFRunLoopWakeUp(rl)
        }
        if let cv = cvDisplayLink {
            CVDisplayLinkStop(cv)
            cvDisplayLink = nil
        }
    }

    @available(macOS 14.0, *)
    private func applyPreferredFrameRateOnRenderThread(now: CFTimeInterval) {
        let (linkObj, wantHigh, maxFPS, alreadyHigh): (AnyObject?, Bool, Float, Bool) = state.withLock { s in
            (s.caDisplayLink, now < s.boostUntil, Float(s.maxFPS), s.highRateApplied)
        }
        guard let link = linkObj as? CADisplayLink else { return }
        if wantHigh != alreadyHigh {
            if wantHigh {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: maxFPS, maximum: maxFPS, preferred: maxFPS)
            } else {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: maxFPS, preferred: maxFPS)
            }
            state.withLock { $0.highRateApplied = wantHigh }
        }
    }

    @available(macOS 14.0, *)
    func displayLinkTick(targetTimestamp: CFTimeInterval, duration: CFTimeInterval) {
        let now = CACurrentMediaTime()
        applyPreferredFrameRateOnRenderThread(now: now)
        renderTick(targetTimestamp: targetTimestamp, duration: duration)
    }

    private func renderTick(targetTimestamp: CFTimeInterval, duration: CFTimeInterval) {
        let now = CACurrentMediaTime()

        let tick = state.withLock { s -> (frame: FrameEnvelope?, clear: Bool, w: Int, h: Int, vsyncEmit: ((UInt64, UInt64) -> Void)?, periodNs: UInt64) in
            var emit: ((UInt64, UInt64) -> Void)?
            var period: UInt64 = 8_333_333
            if s.onVsyncPhase != nil && (now - s.lastVsyncEmit) >= 1.0 {
                s.lastVsyncEmit = now
                emit = s.onVsyncPhase
                period = s.minRefreshNs
            }

            if s.needsClear {
                s.needsClear = false
                s.needsRedraw = false
                return (nil, true, s.drawableWidth, s.drawableHeight, emit, period)
            }

            if let fresh = s.pending {
                s.pending = nil
                s.lastRendered = fresh.snapshotWithoutLease()
                s.needsRedraw = false
                return (fresh, false, s.drawableWidth, s.drawableHeight, emit, period)
            }

            if s.needsRedraw, let prev = s.lastRendered, prev.payload.isValid {
                s.needsRedraw = false
                return (prev, false, s.drawableWidth, s.drawableHeight, emit, period)
            }

            return (nil, false, s.drawableWidth, s.drawableHeight, emit, period)
        }

        if let vsyncEmit = tick.vsyncEmit, tick.periodNs > 0 {
            let dt = targetTimestamp - now
            let phaseNs: UInt64 = dt > 0 ? (UInt64((dt * 1_000_000_000.0).rounded()) % tick.periodNs) : 0
            vsyncEmit(phaseNs, tick.periodNs)
        }

        guard tick.clear || tick.frame != nil else { return }
        guard tick.w > 0, tick.h > 0 else { return }

        autoreleasepool {
            drawMetal(frame: tick.frame, clearOnly: tick.clear)
        }
    }

    private func drawMetal(frame: FrameEnvelope?, clearOnly: Bool) {
        let res = MetalPresenterResources.shared
        guard let device = res.device,
              let queue = res.commandQueue,
              let pipeline = res.pipeline,
              let samplerNear = res.samplerNearest,
              let samplerLin = res.samplerLinear else {
            return
        }

        var srcTex: MTLTexture?
        if !clearOnly, let frame {
            guard let resolved = resolveTexture(for: frame.payload, device: device) else {
                return
            }
            srcTex = resolved
        }

        guard let drawable = metalLayer.nextDrawable(),
              let cb = queue.makeCommandBuffer() else {
            // If drawable wasn't acquired, `frame` drops here and FrameLease.deinit acks immediately.
            return
        }

        let targetTex = drawable.texture
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = targetTex
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        if clearOnly || srcTex == nil {
            rpd.colorAttachments[0].loadAction = .clear
            if let enc = cb.makeRenderCommandEncoder(descriptor: rpd) {
                enc.endEncoding()
            }
            cb.present(drawable)
            cb.commit()
            return
        }

        guard let frame, let srcTex else { return }

        let dw = Double(targetTex.width)
        let dh = Double(targetTex.height)
        let sw = Double(srcTex.width)
        let sh = Double(srcTex.height)
        let aspectDiff = abs((dw * sh) / max(1.0, dh * sw) - 1.0)
        let fillWhole = aspectDiff < 0.01

        rpd.colorAttachments[0].loadAction = fillWhole ? .dontCare : .clear

        guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
        if !fillWhole {
            let scale = min(dw / max(1.0, sw), dh / max(1.0, sh))
            let vw = (sw * scale).rounded()
            let vh = (sh * scale).rounded()
            let vx = ((dw - vw) * 0.5).rounded()
            let vy = ((dh - vh) * 0.5).rounded()
            enc.setViewport(MTLViewport(originX: vx, originY: vy, width: max(1, vw), height: max(1, vh), znear: 0, zfar: 1))
        }

        let exactOneToOne = (targetTex.width == srcTex.width && targetTex.height == srcTex.height)
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentSamplerState(exactOneToOne ? samplerNear : samplerLin, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        // Retain `frame` (CapturedTexture / ShmMapping / FrameLease) until GPU completes all reads.
        cb.addCompletedHandler { _ in
            _ = frame
        }
        cb.present(drawable)
        cb.commit()
    }

    private func resolveTexture(for payload: FramePayload, device: MTLDevice) -> MTLTexture? {
        switch payload {
        case .captured(let captured):
            return captured.texture
        case .shm(let mapping, let width, let height, let stride, let offset, let format):
            return mapping.texture(width: width, height: height, stride: stride, offset: offset, format: format, device: device)
        case .cgImage(let image):
            return uploadCGImage(image, device: device)
        }
    }

    private func uploadCGImage(_ image: CGImage, device: MTLDevice) -> MTLTexture? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        if cgUploadTexture == nil || cgUploadSize.0 != w || cgUploadSize.1 != h {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            desc.storageMode = .shared
            desc.usage = [.shaderRead]
            cgUploadTexture = device.makeTexture(descriptor: desc)
            cgUploadSize = (w, h)
        }
        guard let tex = cgUploadTexture else { return nil }

        let bytesPerRow = w * 4
        var buf = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
        buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            tex.replace(
                region: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: bytesPerRow
            )
        }
        return tex
    }
}

// MARK: - Contract B: Unified Direct-to-Display MetalScreenView

open class MetalScreenView: NSView {
    private let metalLayer = CAMetalLayer()
    private nonisolated let renderer: MetalRenderer
    private weak var attachedFeed: ScreenFeed?
    private var screenObserver: NSObjectProtocol?
    private var profileObserver: NSObjectProtocol?

    public nonisolated var onVsyncPhase: ((UInt64, UInt64) -> Void)? {
        get { renderer.onVsyncPhase }
        set { renderer.onVsyncPhase = newValue }
    }

    public override init(frame frameRect: NSRect) {
        self.renderer = MetalRenderer(layer: metalLayer)
        super.init(frame: frameRect)
        configureMetalLayer()
    }

    public required init?(coder: NSCoder) {
        self.renderer = MetalRenderer(layer: metalLayer)
        super.init(coder: coder)
        configureMetalLayer()
    }

    deinit {
        renderer.stopDisplayLink()
    }

    open override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    private func configureMetalLayer() {
        let res = MetalPresenterResources.shared
        metalLayer.device = res.device
        metalLayer.pixelFormat = .bgra8Unorm
        updateColors()
        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = true
        metalLayer.presentsWithTransaction = false
        metalLayer.displaySyncEnabled = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.backgroundColor = NSColor.black.cgColor
        metalLayer.contentsGravity = .resize
        metalLayer.minificationFilter = .linear
        metalLayer.magnificationFilter = .linear

        layer = metalLayer
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    public func attach(feed: ScreenFeed) {
        if attachedFeed === feed { return }
        attachedFeed?.detach(renderer)
        attachedFeed = feed
        feed.attach(renderer)
        if window != nil && !renderer.isRunning {
            startDisplayLink()
        }
    }

    public func detachFeed() {
        attachedFeed?.detach(renderer)
        attachedFeed = nil
        renderer.dropPending()
        renderer.stopDisplayLink()
    }

    /// Pin ProMotion CADisplayLink at 120 Hz for at least 1.5 s on any user interaction.
    public nonisolated func notifyUserInteraction() {
        renderer.notifyUserInteraction()
    }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let profileObserver {
            NotificationCenter.default.removeObserver(profileObserver)
            self.profileObserver = nil
        }
        guard let window else {
            renderer.stopDisplayLink()
            return
        }
        updateDrawableMetrics()
        updateColors()
        profileObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenProfileNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.updateColors()
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenChange()
        }
        if attachedFeed != nil {
            startDisplayLink()
        }
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableMetrics()
    }

    open override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableMetrics()
    }

    open override func layout() {
        super.layout()
        updateDrawableMetrics()
    }

    /// HarmonyOS draws for the full range of its panel and knows nothing of color
    /// profiles. So its panel is the Mac's display, with the profile chosen in System
    /// Settings. As sRGB the picture used only part of a P3 display and looked pale.
    private func updateColors() {
        let space = (window?.screen ?? NSScreen.main)?.colorSpace?.cgColorSpace
            ?? CGColorSpace(name: CGColorSpace.sRGB)
        if metalLayer.colorspace != space {
            metalLayer.colorspace = space
        }
    }

    private func handleScreenChange() {
        updateDrawableMetrics()
        updateColors()
        if attachedFeed != nil && window != nil {
            startDisplayLink()
        }
    }

    private func updateDrawableMetrics() {
        let screen = window?.screen ?? NSScreen.main
        let scale = window?.backingScaleFactor ?? screen?.backingScaleFactor ?? 2.0
        let pxW = max(1, Int((bounds.width * scale).rounded()))
        let pxH = max(1, Int((bounds.height * scale).rounded()))
        let maxFPS = Double(max(60, screen?.maximumFramesPerSecond ?? 60))
        let minInterval = screen?.minimumRefreshInterval ?? (1.0 / maxFPS)
        let minRefreshNs = UInt64(((minInterval > 0 ? minInterval : (1.0 / maxFPS)) * 1_000_000_000.0).rounded())

        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
        }
        let targetSize = CGSize(width: pxW, height: pxH)
        if metalLayer.drawableSize != targetSize {
            metalLayer.drawableSize = targetSize
        }

        renderer.updateMetrics(width: pxW, height: pxH, maxFPS: maxFPS, minRefreshNs: minRefreshNs)
    }

    private func startDisplayLink() {
        guard window != nil else { return }
        updateDrawableMetrics()
        if #available(macOS 14.0, *) {
            renderer.startCADisplayLink(for: self)
        } else {
            let displayID = (window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
                ?? CGMainDisplayID()
            renderer.startCVDisplayLink(displayID: displayID)
        }
    }
}

// MARK: - Passive SwiftUI ScreenView (Used by PhoneDisplay)

struct ScreenView: NSViewRepresentable {
    let feed: ScreenFeed

    final class PassivePanel: MetalScreenView {
        // SwiftUI handles phone touch gestures.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> PassivePanel {
        let view = PassivePanel()
        view.attach(feed: feed)
        return view
    }

    func updateNSView(_ view: PassivePanel, context: Context) {
        view.attach(feed: feed)
    }

    static func dismantleNSView(_ view: PassivePanel, coordinator: ()) {
        view.detachFeed()
    }
}

// MARK: - Contract A Client: Zero-Copy SharedDisplay

/// Viewer for the bundled QEMU's shared memory display (`ui/shm-display.c`).
/// Speaks Contract A (48-byte ShmMsg + SCM_RIGHTS fds, 8-byte ShmAck) with zero CPU copies.
final class SharedDisplay {
    private let path: String
    private let device: MTLDevice? = MetalPresenterResources.shared.device
    private let capturePool = PrivateTexturePool()
    private let visibilityQueue = DispatchQueue(label: "org.macmony.visibility", qos: .utility)

    private struct ControlState {
        var stopped = false
        var connection: ShmConnection?
    }
    private let control = OSAllocatedUnfairLock(initialState: ControlState())

    private var ring: [ShmMapping?] = [nil, nil, nil]
    private var blobs: [UInt32: ShmMapping] = [:]
    private var lastSize = CGSize.zero
    private var lastVisibilityCheck: CFTimeInterval = 0
    private struct VisibilityState {
        var busy = false
        var lastVisible: Bool?
    }
    private let visibilityState = OSAllocatedUnfairLock(initialState: VisibilityState())

    init(path: String) {
        self.path = path
    }

    func stop() {
        let conn: ShmConnection? = control.withLock { s in
            s.stopped = true
            return s.connection
        }
        conn?.shutdownRead()
    }

    /// Runs with automatic reconnect on transient disconnects until `shouldContinue()` returns false.
    func run(
        feed: ScreenFeed,
        shouldContinue: () -> Bool,
        onSize: @escaping (CGSize) -> Void,
        onVisibility: @escaping (Bool) -> Void
    ) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)

        while shouldContinue() && !control.withLock({ $0.stopped }) {
            let fd: Int32
            do {
                fd = try openLocalSocket(path)
            } catch {
                if !shouldContinue() || control.withLock({ $0.stopped }) { break }
                Thread.sleep(forTimeInterval: 0.1)
                continue
            }

            let conn = ShmConnection(fd: fd)
            control.withLock { $0.connection = conn }

            do {
                try receiveLoop(conn: conn, feed: feed, shouldContinue: shouldContinue, onSize: onSize, onVisibility: onVisibility)
            } catch {
                // Transient disconnect: release mappings and reconnect while VM is still alive.
            }

            conn.close()
            control.withLock { s in
                if s.connection === conn { s.connection = nil }
            }
            dropMappings()

            if !shouldContinue() || control.withLock({ $0.stopped }) { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func dropMappings() {
        for i in 0..<ring.count {
            ring[i]?.markDeleted()
            ring[i] = nil
        }
        for (_, mapping) in blobs {
            mapping.markDeleted()
        }
        blobs.removeAll()
        capturePool.reset()
    }

    private func receiveLoop(
        conn: ShmConnection,
        feed: ScreenFeed,
        shouldContinue: () -> Bool,
        onSize: @escaping (CGSize) -> Void,
        onVisibility: @escaping (Bool) -> Void
    ) throws {
        while shouldContinue() && !control.withLock({ $0.stopped }) {
            let (msg, fd) = try conn.recvMsg()
            defer {
                if fd >= 0 { Darwin.close(fd) }
            }

            guard let kind = ShmMsgKind(rawValue: msg.kind) else { continue }

            switch kind {
            case .ringInit:
                let slot = Int(msg.id)
                guard (0..<ring.count).contains(slot), fd >= 0 else { continue }
                ring[slot]?.markDeleted()
                ring[slot] = ShmMapping(fd: fd, size: Int(msg.size), device: device)

            case .ringFrame:
                let slot = Int(msg.id)
                let w = Int(msg.width), h = Int(msg.height)
                let stride = Int(msg.stride), offset = Int(msg.offset)
                guard (0..<ring.count).contains(slot),
                      let mapping = ring[slot],
                      (1...8192).contains(w), (1...8192).contains(h),
                      stride >= w * 4, offset + stride * h <= mapping.mappedLength else {
                    conn.sendAck(kind: ShmAckKind.ringRelease.rawValue, id: msg.id)
                    continue
                }
                let lease = FrameLease(connection: conn, ackKind: ShmAckKind.ringRelease.rawValue, ackId: msg.id)
                deliverFrame(
                    mapping: mapping,
                    width: w,
                    height: h,
                    stride: stride,
                    offset: offset,
                    format: msg.format,
                    lease: lease,
                    feed: feed,
                    onSize: onSize,
                    onVisibility: onVisibility
                )

            case .blobAdd:
                guard fd >= 0 else { continue }
                blobs[msg.id]?.markDeleted()
                if let mapping = ShmMapping(fd: fd, size: Int(msg.size), device: device) {
                    blobs[msg.id] = mapping
                } else {
                    blobs.removeValue(forKey: msg.id)
                }

            case .blobFrame:
                let w = Int(msg.width), h = Int(msg.height)
                let stride = Int(msg.stride), offset = Int(msg.offset)
                guard let mapping = blobs[msg.id],
                      (1...8192).contains(w), (1...8192).contains(h),
                      stride >= w * 4, offset + stride * h <= mapping.mappedLength else {
                    conn.sendAck(kind: ShmAckKind.blobRelease.rawValue, id: msg.id)
                    continue
                }
                let lease = FrameLease(connection: conn, ackKind: ShmAckKind.blobRelease.rawValue, ackId: msg.id)
                deliverFrame(
                    mapping: mapping,
                    width: w,
                    height: h,
                    stride: stride,
                    offset: offset,
                    format: msg.format,
                    lease: lease,
                    feed: feed,
                    onSize: onSize,
                    onVisibility: onVisibility
                )

            case .blobDel:
                if let old = blobs.removeValue(forKey: msg.id) {
                    old.markDeleted()
                }
            }
        }
    }

    private func deliverFrame(
        mapping: ShmMapping,
        width: Int,
        height: Int,
        stride: Int,
        offset: Int,
        format: UInt32,
        lease: FrameLease,
        feed: ScreenFeed,
        onSize: @escaping (CGSize) -> Void,
        onVisibility: @escaping (Bool) -> Void
    ) {
        let size = CGSize(width: width, height: height)
        if size != lastSize {
            lastSize = size
            onSize(size)
        }

        // Immediately snapshot the shared memory frame into an immutable private GPU
        // texture on the shared Metal queue (~0.12 ms, 0% CPU) so:
        // 1) ShmAck (BLOB_RELEASE / RING_RELEASE) returns in ~0.15 ms instead of waiting
        //    up to 8.33 ms for CADisplayLink, preventing guest swapchain overwrites/stalls.
        // 2) CADisplayLink and resize redraws never read a recycled/unleased ShmMapping.
        if let captured = captureOnGPU(
            mapping: mapping,
            width: width,
            height: height,
            stride: stride,
            offset: offset,
            format: format,
            lease: lease
        ) {
            feed.publish(payload: .captured(captured), lease: nil)
        } else {
            feed.publish(
                payload: .shm(mapping: mapping, width: width, height: height, stride: stride, offset: offset, format: format),
                lease: lease
            )
        }

        // Throttled asynchronous visibility check (~4 Hz when visible, ~10 Hz when dark).
        // Never holds FrameLease or blocks ShmAck.
        let now = CACurrentMediaTime()
        let acquired = visibilityState.withLock { s -> Bool in
            let interval: CFTimeInterval = (s.lastVisible == true) ? 0.25 : 0.10
            guard !s.busy, (now - lastVisibilityCheck) >= interval else { return false }
            s.busy = true
            return true
        }
        guard acquired else { return }
        lastVisibilityCheck = now

        visibilityQueue.async { [weak self] in
            defer { self?.visibilityState.withLock { $0.busy = false } }
            guard !mapping.isDeleted else { return }
            let end = min(offset + stride * height, mapping.logicalSize) - 3
            guard end > offset else { return }
            let bytes = mapping.pointer.assumingMemoryBound(to: UInt8.self)
            var visible = false
            for i in Swift.stride(from: offset, to: end, by: 388) {
                if bytes[i] > 12 || bytes[i + 1] > 12 || bytes[i + 2] > 12 {
                    visible = true
                    break
                }
            }
            let isVisible = visible
            guard let self else { return }
            let changed: Bool = self.visibilityState.withLock { s in
                if s.lastVisible != isVisible {
                    s.lastVisible = isVisible
                    return true
                }
                return false
            }
            if changed {
                onVisibility(isVisible)
            }
        }
    }

    private func captureOnGPU(
        mapping: ShmMapping,
        width: Int,
        height: Int,
        stride: Int,
        offset: Int,
        format: UInt32,
        lease: FrameLease
    ) -> CapturedTexture? {
        let res = MetalPresenterResources.shared
        guard let device = res.device,
              let queue = res.commandQueue,
              let pipeline = res.pipeline,
              let sampler = res.samplerNearest,
              let srcTex = mapping.texture(width: width, height: height, stride: stride, offset: offset, format: format, device: device),
              let dstTex = capturePool.acquire(width: width, height: height, device: device) else {
            return nil
        }

        let captured = CapturedTexture(texture: dstTex, pool: capturePool)
        let ok: Bool = autoreleasepool {
            guard let cb = queue.makeCommandBuffer() else { return false }
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = dstTex
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store
            guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return false }
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(srcTex, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            // Retain mapping, lease, and destination until GPU reads finish (~0.15 ms);
            // FrameLease.deinit then sends ShmAck immediately.
            cb.addCompletedHandler { _ in
                _ = mapping
                _ = lease
                _ = captured
            }
            cb.commit()
            return true
        }
        return ok ? captured : nil
    }
}
