// Opens media files as a receiver's client would show them, on the Mac
// running the Share extension check (app/tool/test-incoming-media-share-ios.sh):
// a photo is decoded to pixels, a video has a frame decoded from it.
//
//   xcrun swiftc -o open_media open_media.swift && ./open_media FILE...
//
// Prints one JSON line per file: {"path", "kind": "image" | "video",
// "width", "height", "duration_ms" (video)} once decoded, or {"path",
// "error"}. Exits 1 if any file couldn't be decoded.
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

func decodeImage(_ url: URL) throws -> [String: Any] {
  guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0,
    let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
  else { throw NSError(domain: "open_media", code: 1, userInfo: [NSLocalizedDescriptionKey: "not a decodable image"]) }
  try requirePixels(image)
  return ["kind": "image", "width": image.width, "height": image.height]
}

func decodeVideo(_ url: URL) throws -> [String: Any] {
  let asset = AVURLAsset(url: url)
  guard !asset.tracks(withMediaType: .video).isEmpty else {
    throw NSError(domain: "open_media", code: 2, userInfo: [NSLocalizedDescriptionKey: "no video track"])
  }
  let generator = AVAssetImageGenerator(asset: asset)
  generator.appliesPreferredTrackTransform = true
  generator.requestedTimeToleranceBefore = .zero
  generator.requestedTimeToleranceAfter = .positiveInfinity
  let frame = try generator.copyCGImage(at: .zero, actualTime: nil)
  try requirePixels(frame)
  return [
    "kind": "video", "width": frame.width, "height": frame.height,
    "duration_ms": Int((asset.duration.seconds * 1000).rounded()),
  ]
}

/// Draws the image, so its data is really decoded, and checks it isn't
/// empty.
func requirePixels(_ image: CGImage) throws {
  let width = min(image.width, 64)
  let height = min(image.height, 64)
  guard width > 0, height > 0,
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  else { throw NSError(domain: "open_media", code: 3, userInfo: [NSLocalizedDescriptionKey: "empty image"]) }
  context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
}

var failed = false
for path in CommandLine.arguments.dropFirst() {
  let url = URL(fileURLWithPath: path)
  var line: [String: Any] = ["path": path]
  do {
    // Images first; anything ImageIO can't read is tried as a video.
    let decoded = try (try? decodeImage(url)) ?? decodeVideo(url)
    line.merge(decoded) { $1 }
  } catch {
    line["error"] = error.localizedDescription
    failed = true
  }
  let data = try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
  print(String(decoding: data, as: UTF8.self))
}
exit(failed ? 1 : 0)
