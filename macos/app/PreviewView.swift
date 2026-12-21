// SPDX-License-Identifier: BSD-3-Clause
import MetalKit
import SwiftUI

/// Draws the engine's latest frame. UYVY is uploaded as-is (one RGBA texel
/// = U Y0 V Y1, two pixels) and converted in the fragment shader, which also
/// does the preview deinterlacing. Compiled at run time so building needs
/// only the Command Line Tools, not Xcode's Metal compiler.
private let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VOut { float4 pos [[position]]; float2 uv; };

vertex VOut gv_vertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid & 1) ? 1.0 : -1.0, (vid & 2) ? -1.0 : 1.0);
    VOut o;
    o.pos = float4(p, 0.0, 1.0);
    o.uv = float2((p.x + 1.0) * 0.5, (1.0 - p.y) * 0.5);
    return o;
}

struct Uniforms { int height; int mode; int field; int pad; };

static float3 yuv_at(texture2d<float, access::read> t, int x, int line) {
    float4 q = t.read(uint2(uint(x >> 1), uint(line)));
    return float3((x & 1) ? q.a : q.g, q.r, q.b);
}

static float3 line_sample(texture2d<float, access::read> t, float fx, int line) {
    float px = fx - 0.5;
    float fl = floor(px);
    float f = px - fl;
    int x0 = clamp(int(fl), 0, 719);
    int x1 = clamp(int(fl) + 1, 0, 719);
    return mix(yuv_at(t, x0, line), yuv_at(t, x1, line), f);
}

fragment float4 gv_fragment(VOut in [[stage_in]],
                            texture2d<float, access::read> t [[texture(0)]],
                            constant Uniforms &u [[buffer(0)]]) {
    int H = u.height;
    float fx = in.uv.x * 720.0;
    float fy = in.uv.y * float(H);
    float3 c;
    if (u.mode == 0) {                 // weave: the frame as stored
        c = line_sample(t, fx, clamp(int(fy), 0, H - 1));
    } else if (u.mode == 1) {          // blend the two fields
        int l = clamp(int(fy), 0, H - 1);
        c = 0.5 * (line_sample(t, fx, l) + line_sample(t, fx, l ^ 1));
    } else {                           // bob: one field, interpolated
        int f = u.field;
        float pos = (fy - 0.5 - float(f)) * 0.5;
        float pl = floor(pos);
        float w = pos - pl;
        int n = H / 2;
        int a = clamp(int(pl), 0, n - 1);
        int b = clamp(int(pl) + 1, 0, n - 1);
        c = mix(line_sample(t, fx, 2 * a + f), line_sample(t, fx, 2 * b + f), w);
    }
    // BT.601 studio range to RGB
    float y = (c.x - 16.0 / 255.0) * (255.0 / 219.0);
    float cb = (c.y - 128.0 / 255.0) * (255.0 / 224.0);
    float cr = (c.z - 128.0 / 255.0) * (255.0 / 224.0);
    float3 rgb = float3(y + 1.402 * cr,
                        y - 0.344136 * cb - 0.714136 * cr,
                        y + 1.772 * cb);
    return float4(saturate(rgb), 1.0);
}
"""

final class PreviewRenderer: NSObject, MTKViewDelegate {
    private let gv: OpaquePointer
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let device: MTLDevice
    // a few textures in rotation so an upload never lands on one the GPU
    // is still reading
    private var textures: [MTLTexture] = []
    private var texHeight = 0
    private var current = -1
    private var lastSeq: UInt64 = 0
    private var arrival: CFTimeInterval = 0

    var mode: DeinterlaceMode = .bob
    var fieldDuration: CFTimeInterval = 1001.0 / 60000.0

    init?(gv: OpaquePointer, view: MTKView) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        do {
            let lib = try device.makeLibrary(source: shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "gv_vertex")
            desc.fragmentFunction = lib.makeFunction(name: "gv_fragment")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            NSLog("GV Capture: preview shader: \(error)")
            return nil
        }
        self.gv = gv
        self.device = device
        self.queue = queue
        super.init()
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 120
        view.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        view.delegate = self
    }

    private func makeTextures(height: Int) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                         width: Int(GVS_WIDTH) / 2, height: height,
                                                         mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        textures = (0..<3).compactMap { _ in device.makeTexture(descriptor: d) }
        texHeight = height
        current = -1
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        var seq: UInt64 = 0
        var h: Int32 = 0
        if let p = gvs_preview_acquire(gv, &seq, &h), seq != lastSeq, h > 0 {
            if Int(h) != texHeight { makeTextures(height: Int(h)) }
            if textures.count == 3 {
                current = (current + 1) % 3
                textures[current].replace(region: MTLRegionMake2D(0, 0, Int(GVS_WIDTH) / 2, Int(h)),
                                          mipmapLevel: 0, withBytes: p, bytesPerRow: Int(GVS_LINE_BYTES))
            }
            lastSeq = seq
            arrival = CACurrentMediaTime()
        }
        gvs_preview_release(gv)

        guard let rpd = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer(),
              let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
        if current >= 0 {
            // letterbox to the picture's display aspect
            let ds = view.drawableSize
            var w = ds.width, hh = ds.height
            if w / hh > fullLineAspect { w = hh * fullLineAspect } else { hh = w / fullLineAspect }
            enc.setViewport(MTLViewport(originX: (ds.width - w) / 2, originY: (ds.height - hh) / 2,
                                        width: w, height: hh, znear: 0, zfar: 1))
            // bob: top field first, the bottom one half a frame later
            let field: Int32 = mode == .bob && CACurrentMediaTime() - arrival >= fieldDuration ? 1 : 0
            var u: [Int32] = [Int32(texHeight), Int32(mode.rawValue), field, 0]
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(textures[current], index: 0)
            enc.setFragmentBytes(&u, length: MemoryLayout<Int32>.size * 4, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }
}

struct PreviewView: NSViewRepresentable {
    let gv: OpaquePointer
    let mode: DeinterlaceMode
    let standard: VideoStandard

    final class Coordinator {
        var renderer: PreviewRenderer?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero)
        context.coordinator.renderer = PreviewRenderer(gv: gv, view: v)
        update(context.coordinator)
        return v
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        update(context.coordinator)
    }

    private func update(_ c: Coordinator) {
        c.renderer?.mode = mode
        c.renderer?.fieldDuration = standard.frameDuration / 2
    }
}
