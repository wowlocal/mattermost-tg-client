// Text on a simulator screenshot, with its position in screen points (Phase 4E).
//
//   relay-ocr <screenshot.png> <scale> [x,y,w,h ...]
//
// With regions (pixels): one array per region, each read as its own picture, frames in points of the whole screenshot.
//
// Prints one JSON array: [{"text": "...", "x": .., "y": .., "w": .., "h": ..}], frames in points (pixels / scale),
// origin top left. tools/relay-axe.py compiles this once (`xcrun swiftc -O`) and uses it for what AXe's accessibility
// tree doesn't show: Telegram's alerts and action sheets, the tab bar, the chat list header.
import AppKit
import Foundation
import Vision

let args = CommandLine.arguments
guard args.count >= 3, let scale = Double(args[2]), let image = NSImage(contentsOfFile: args[1]),
      let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    FileHandle.standardError.write("usage: relay-ocr <png> <scale>\n".data(using: .utf8)!)
    exit(2)
}

func read(_ image: CGImage, dx: Double, dy: Double) throws -> [[String: Any]] {
let width = Double(image.width)
let height = Double(image.height)
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.usesLanguageCorrection = false
// Run on the CPU, not the Neural Engine. On Mojo (2026-12-15) ANECompilerService spun for hours and every
// ANE-backed request hung or failed with e5rtError 13; only root can restart that service. CPU recognition of one
// screenshot stays well under a second. RELAY_OCR_ANE=1 restores Vision's default device choice.
if ProcessInfo.processInfo.environment["RELAY_OCR_ANE"] != "1",
   let stages = try? request.supportedComputeStageDevices {
    for (stage, devices) in stages {
        if let cpu = devices.first(where: { if case .cpu = $0 { return true } else { return false } }) {
            request.setComputeDevice(cpu, for: stage)
        }
    }
}
let handler = VNImageRequestHandler(cgImage: image, options: [:])
try handler.perform([request])

var out: [[String: Any]] = []
for observation in request.results ?? [] {
    guard let candidate = observation.topCandidates(1).first else { continue }
    let box = observation.boundingBox  // normalized, origin bottom left
    out.append([
        "text": candidate.string,
        "x": (dx + box.minX * width) / scale,
        "y": (dy + (1.0 - box.maxY) * height) / scale,
        "w": box.width * width / scale,
        "h": box.height * height / scale,
    ])
}
return out
}

let regions = args.dropFirst(3).map { $0.split(separator: ",").compactMap { Double($0) } }
let result: Any
if regions.isEmpty {
    result = try read(cgImage, dx: 0, dy: 0)
} else {
    var lists = [[[String: Any]]?](repeating: nil, count: regions.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: regions.count) { i in
        let r = regions[i]
        guard r.count == 4, let part = cgImage.cropping(to: CGRect(x: r[0], y: r[1], width: r[2], height: r[3])) else { return }
        let list = try? read(part, dx: r[0], dy: r[1])
        lock.lock()
        lists[i] = list
        lock.unlock()
    }
    guard !lists.contains(where: { $0 == nil }) else {
        FileHandle.standardError.write("relay-ocr: a region could not be read\n".data(using: .utf8)!)
        exit(3)
    }
    result = lists.map { $0! }
}
let data = try JSONSerialization.data(withJSONObject: result, options: [])
FileHandle.standardOutput.write(data)
