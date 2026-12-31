import Accelerate
import AppKit
import Darwin
import IOSurface
import SwiftUI

/// The latest picture of the virtual machine and the views that show it.
/// Frames go straight to their layers. Publishing each one would rebuild the
/// whole window 120 times a second.
final class ScreenFeed {
    private var latest:Any?
    private let views=NSHashTable<NSView>.weakObjects()
    func show(_ picture:Any?) {
        latest=picture
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in views.allObjects { view.layer?.contents=picture }
        CATransaction.commit()
    }
    func attach(_ view:NSView) {
        views.add(view)
        view.layer?.contents=latest
    }
}

struct ScreenView: NSViewRepresentable {
    let feed:ScreenFeed
    final class Panel: NSView {
        // SwiftUI handles the gestures.
        override func hitTest(_ point:NSPoint)->NSView? { nil }
    }
    func makeNSView(context:Context)->Panel {
        let view=Panel()
        let layer=CALayer()
        layer.contentsGravity = .resize
        layer.minificationFilter = .trilinear
        layer.isOpaque=true
        layer.backgroundColor=NSColor.black.cgColor
        view.layer=layer
        view.wantsLayer=true
        feed.attach(view)
        return view
    }
    func updateNSView(_ view:Panel,context:Context) {}
}

/// Viewer for the bundled QEMU's shared memory display, see ui/shm-display.c
/// in vm/gpu/qemu.patch.
final class SharedDisplay {
    private let fd:Int32
    private let path:String
    private var pixels:UnsafeMutableRawPointer?
    private var length=0
    private var file:UInt32=0
    private var surfaces:[IOSurface]=[]
    init(path:String) throws {
        self.path=path
        fd=try openLocalSocket(path)
    }
    deinit {
        if let pixels {munmap(pixels,length)}
        Darwin.close(fd)
    }
    private func map(_ number:UInt32,_ size:Int) throws {
        if let pixels {munmap(pixels,length)}
        pixels=nil
        let source=Darwin.open("\(path).\(number)",O_RDONLY|O_NOFOLLOW|O_CLOEXEC)
        guard source>=0 else {throw ScreenError.disconnected}
        defer {Darwin.close(source)}
        var info=stat()
        guard fstat(source,&info)==0,info.st_size>=off_t(size),
              let memory=mmap(nil,size,PROT_READ,MAP_SHARED,source,0),memory != MAP_FAILED else {throw ScreenError.protocolMismatch}
        pixels=memory;length=size;file=number
    }
    private func spare(_ width:Int,_ height:Int) throws -> IOSurface {
        guard surfaces.count<8,let new=IOSurface(properties:[.width:width,.height:height,.bytesPerElement:4,
                                                             .pixelFormat:kCVPixelFormatType_32BGRA]) else {throw ScreenError.disconnected}
        if let space=CGColorSpace(name:CGColorSpace.sRGB)?.copyPropertyList() {
            IOSurfaceSetValue(new,kIOSurfaceColorSpace,space)
        }
        surfaces.append(new)
        return new
    }
    private func surface(_ width:Int,_ height:Int) throws -> IOSurface {
        if surfaces.first?.width != width || surfaces.first?.height != height {
            surfaces=[]
            for _ in 0..<4 {_=try spare(width,height)}
        }
        // Take turns, but never draw over one that is on screen.
        guard let next=surfaces.firstIndex(where:{!$0.isInUse}) else {return try spare(width,height)}
        let chosen=surfaces.remove(at:next)
        surfaces.append(chosen)
        return chosen
    }
    func receive(_ deliver:(IOSurface,Bool)->Void) throws {
        while true {
            var frame=(UInt32(0),UInt32(0),UInt32(0),UInt32(0),UInt32(0),UInt32(0))
            let size=MemoryLayout.size(ofValue:frame)
            let count=withUnsafeMutableBytes(of:&frame){ raw->Int in
                while true {
                    let n=recv(fd,raw.baseAddress!,size,MSG_WAITALL)
                    if n>=0 || errno != EINTR {return n}
                }
            }
            guard count==size else {throw ScreenError.disconnected}
            let (magic,number,w,h,row,_)=frame
            guard magic==0x4d52464d,(1...8192).contains(w),(1...8192).contains(h),row==w*4 else {throw ScreenError.protocolMismatch}
            let width=Int(w),height=Int(h),stride=Int(row)
            if number != file || pixels==nil {try map(number,stride*height)}
            let target=try surface(width,height)
            target.lock(options:[],seed:nil)
            var from=vImage_Buffer(data:pixels!,height:vImagePixelCount(height),width:vImagePixelCount(width),rowBytes:stride)
            var to=vImage_Buffer(data:target.baseAddress,height:vImagePixelCount(height),width:vImagePixelCount(width),rowBytes:target.bytesPerRow)
            // The guest writes RGBX, layers want BGRA with an opaque alpha.
            let failed=vImagePermuteChannelsWithMaskedInsert_ARGB8888(&from,&to,[2,1,0,3],0b0001,[0,0,0,255],vImage_Flags(kvImageNoFlags))
            target.unlock(options:[],seed:nil)
            guard failed==kvImageNoError else {throw ScreenError.protocolMismatch}
            let bytes=pixels!.assumingMemoryBound(to:UInt8.self)
            var visible=false
            for i in Swift.stride(from:0,to:stride*height-3,by:388) where bytes[i]>12 || bytes[i+1]>12 || bytes[i+2]>12 {
                visible=true
                break
            }
            // The picture is ours now, the next one may be written.
            var done:UInt8=1
            guard Darwin.send(fd,&done,1,0)==1 else {throw ScreenError.disconnected}
            deliver(target,visible)
        }
    }
}
