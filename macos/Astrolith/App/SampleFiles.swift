// Files made up for the checks, here and in the UI tests: nothing of
// anybody's is needed.

import AVFoundation
import UIKit

enum SampleFiles {
    static func pdf(_ to: URL, pages: Int, _ name: String, _ size: CGSize = CGSize(width: 595, height: 842)) {
        try? UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size)).writePDF(to: to) { c in
            for n in 1...pages {
                c.beginPage()
                (("\(name) \(n)") as NSString).draw(at: CGPoint(x: 40, y: 40), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 40)])
                UIColor(hue: CGFloat(n % 7) / 7, saturation: 0.6, brightness: 0.9, alpha: 1).setFill()
                UIRectFill(CGRect(x: 40, y: 110, width: size.width - 80, height: size.height * 0.2))
                let text = String(repeating: "Тесто стоит двадцать минут, и только потом сковорода идёт на огонь. ", count: 24)
                (text as NSString).draw(in: CGRect(x: 40, y: size.height * 0.2 + 130, width: size.width - 80, height: size.height * 0.6), withAttributes: [.font: UIFont.systemFont(ofSize: 13)])
            }
        }
    }

    static func sound(_ to: URL, seconds: Double) {
        guard let f = AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1), let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(22050 * seconds)) else { return }
        b.frameLength = b.frameCapacity
        for i in 0..<Int(b.frameLength) { b.floatChannelData![0][i] = 0.001 * sin(Float(i) * 0.1) }
        let file = try? AVAudioFile(forWriting: to, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 22050, AVNumberOfChannelsKey: 1])
        try? file?.write(from: b)
    }

    static func film(_ to: URL) async {
        guard let w = try? AVAssetWriter(outputURL: to, fileType: .mp4) else { return }
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 160])
        let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 160])
        w.add(i)
        w.startWriting()
        w.startSession(atSourceTime: .zero)
        for n in 0..<20 {
            var b: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 160, kCVPixelFormatType_32BGRA, nil, &b)
            guard let b else { return }
            CVPixelBufferLockBaseAddress(b, [])
            memset(CVPixelBufferGetBaseAddress(b), Int32(60 + n * 6), CVPixelBufferGetDataSize(b))
            CVPixelBufferUnlockBaseAddress(b, [])
            while !i.isReadyForMoreMediaData { try? await Task.sleep(for: .milliseconds(2)) }
            a.append(b, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 10))
        }
        i.markAsFinished()
        await w.finishWriting()
    }

    static let canvas = #"{"nodes":[{"id":"a","type":"text","x":0,"y":0,"width":240,"height":120,"text":"**Тесто**","color":"2"},{"id":"b","type":"file","x":320,"y":0,"width":240,"height":120,"file":"Блин.svg"}],"edges":[{"id":"1","fromNode":"a","fromSide":"right","toNode":"b","toSide":"left"}]}"#
    static let svg = ##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 300 200"><ellipse cx="150" cy="100" rx="130" ry="70" fill="#e8a23c"/></svg>"##
}
