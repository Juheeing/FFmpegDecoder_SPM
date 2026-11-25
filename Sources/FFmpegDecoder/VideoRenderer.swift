import Foundation
import CoreImage
import CoreGraphics
import FFmpegHeaders
import FFmpegCBridge

final class VideoRenderer {

    private var swsCtx: OpaquePointer?
    private var dst_data = [UnsafeMutablePointer<UInt8>?](repeating: nil, count: 4)
    private var dst_linesize = [Int32](repeating: 0, count: 4)

    /// 디코딩된 프레임을 CIImage로 변환해 completion에 전달. main thread에서 호출됨.
    func render(frame: UnsafeMutablePointer<AVFrame>,
                outputSize: CGSize,
                rotationDegrees: Int,
                completion: @escaping (CIImage) -> Void) {

        // VideoToolbox: CVPixelBuffer → CIImage (sws_scale 없음)
        if frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            guard let rawPtr = frame.pointee.data.3 else { return }
            let retained = Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(rawPtr)).retain()
            DispatchQueue.main.async {
                let pixelBuffer = retained.takeRetainedValue()
                completion(Self.rotate(CIImage(cvPixelBuffer: pixelBuffer), degrees: rotationDegrees))
            }
            return
        }

        // Software decode: swscale → RGBA → CIImage
        let width = frame.pointee.width
        let height = frame.pointee.height
        let frameFmt = AVPixelFormat(rawValue: frame.pointee.format)

        if swsCtx == nil {
            swsCtx = sws_getContext(
                width, height, frameFmt,
                Int32(outputSize.width), Int32(outputSize.height),
                AV_PIX_FMT_RGBA, SWS_FAST_BILINEAR, nil, nil, nil
            )
            dst_data.withUnsafeMutableBufferPointer { dataBuf in
                dst_linesize.withUnsafeMutableBufferPointer { sizeBuf in
                    _ = av_image_alloc(dataBuf.baseAddress, sizeBuf.baseAddress,
                                       Int32(outputSize.width), Int32(outputSize.height),
                                       AV_PIX_FMT_RGBA, 1)
                }
            }
        }

        var srcData = [UnsafePointer<UInt8>?](repeating: nil, count: 8)
        withUnsafeBytes(of: frame.pointee.data) { raw in
            let ptrs = raw.bindMemory(to: UnsafePointer<UInt8>?.self)
            for i in 0..<min(8, ptrs.count) { srcData[i] = ptrs[i] }
        }
        var srcStride = [Int32](repeating: 0, count: 8)
        withUnsafeBytes(of: frame.pointee.linesize) { raw in
            let sizes = raw.bindMemory(to: Int32.self)
            for i in 0..<min(8, sizes.count) { srcStride[i] = sizes[i] }
        }

        srcData.withUnsafeBufferPointer { srcBuf in
            srcStride.withUnsafeBufferPointer { strideBuf in
                dst_data.withUnsafeBufferPointer { dstBuf in
                    dst_linesize.withUnsafeBufferPointer { dstStrideBuf in
                        _ = sws_scale(swsCtx, srcBuf.baseAddress, strideBuf.baseAddress,
                                      0, height, dstBuf.baseAddress, dstStrideBuf.baseAddress)
                    }
                }
            }
        }

        guard let firstPtr = dst_data[0] else { return }
        let linesize = dst_linesize[0]
        let imageData = Data(bytes: firstPtr, count: Int(linesize) * Int(height))

        DispatchQueue.main.async {
            let ci = CIImage(bitmapData: imageData,
                             bytesPerRow: Int(linesize),
                             size: CGSize(width: Int(width), height: Int(height)),
                             format: .RGBA8,
                             colorSpace: CGColorSpaceCreateDeviceRGB())
            completion(Self.rotate(ci, degrees: rotationDegrees))
        }
    }

    func freeResources() {
        if let ctx = swsCtx { sws_freeContext(ctx); swsCtx = nil }
        if let ptr = dst_data[0] { av_free(UnsafeMutableRawPointer(ptr)); dst_data[0] = nil }
    }

    private static func rotate(_ image: CIImage, degrees: Int) -> CIImage {
        guard degrees == 90 || degrees == 270 else { return image }
        let radians: CGFloat = degrees == 90 ? -.pi / 2 : .pi / 2
        let rotated = image.transformed(by: CGAffineTransform(rotationAngle: radians))
        return rotated.transformed(by: CGAffineTransform(translationX: -rotated.extent.minX,
                                                          y: -rotated.extent.minY))
    }
}
