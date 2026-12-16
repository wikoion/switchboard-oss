import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One photo or video, copied into the extension's own directory while the
/// provider's file was still there to copy.
struct StagedItem: Equatable {
  enum Kind: String {
    case image, video
  }

  let kind: Kind
  let url: URL
  let mimeType: String
  let fileName: String
  let width: Int?
  let height: Int?
  let durationMs: Int?
  /// Fixed for this item, so sending it again after a failure can't post
  /// it twice.
  let transactionId: String

  /// "Photo 2", "Video 1": how the results name it.
  var label: String = ""

  var request: [String: Any] {
    var r: [String: Any] = [
      "path": url.path, "mime_type": mimeType, "file_name": fileName, "transaction_id": transactionId,
      "label": label,
    ]
    if let width { r["width"] = width }
    if let height { r["height"] = height }
    if let durationMs { r["duration_ms"] = durationMs }
    return r
  }
}

/// Copies the shared photos and videos into a directory of the extension's
/// own, one typed file each, and removes it when done.
final class MediaStager {
  let directory: URL

  init(fileManager: FileManager = .default) {
    directory = fileManager.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
  }

  /// The kind of each provider, in order; nil for one that is neither.
  static func kind(of provider: NSItemProvider) -> StagedItem.Kind? {
    if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) { return .video }
    if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) { return .image }
    return nil
  }

  /// Stages every provider, in order. A provider that can't be copied gives
  /// an error in its place, so the person sees which one. Cancelling the
  /// task cancels the provider's load under way and stages nothing more.
  func stage(_ providers: [NSItemProvider]) async -> [Result<StagedItem, ShareError>] {
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var results: [Result<StagedItem, ShareError>] = []
    var counts: [StagedItem.Kind: Int] = [:]
    for (index, provider) in providers.enumerated() {
      if Task.isCancelled { break }
      guard let kind = Self.kind(of: provider) else {
        results.append(.failure(ShareError(message: "Item \(index + 1) isn't a photo or video.")))
        continue
      }
      counts[kind, default: 0] += 1
      let label = "\(kind == .image ? "Photo" : "Video") \(counts[kind]!)"
      do {
        var item = try await stage(provider, kind: kind, index: index)
        item.label = label
        results.append(.success(item))
      } catch {
        results.append(.failure(ShareError(message: "\(label) couldn't be read.")))
      }
    }
    return results
  }

  private func stage(_ provider: NSItemProvider, kind: StagedItem.Kind, index: Int) async throws -> StagedItem {
    let wanted = kind == .video ? UTType.movie : UTType.image
    let typeId =
      provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: wanted) == true } ?? wanted.identifier
    let loading = LoadProgress()
    let copied: URL = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { done in
        // The provider's file only lasts until this handler returns: copy
        // it now.
        let progress = provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, error in
          guard let url, !loading.isCancelled else {
            done.resume(throwing: error ?? CancellationError())
            return
          }
          let ext =
            url.pathExtension.isEmpty ? (UTType(typeId)?.preferredFilenameExtension ?? "bin") : url.pathExtension
          let target = self.directory.appendingPathComponent("\(index).\(ext.lowercased())")
          do {
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.copyItem(at: url, to: target)
            done.resume(returning: target)
          } catch {
            done.resume(throwing: error)
          }
        }
        loading.set(progress)
      }
    } onCancel: {
      loading.cancel()
    }
    try Task.checkCancellation()
    let original = provider.suggestedName
    switch kind {
    case .image:
      return try image(at: copied, suggestedName: original)
    case .video:
      return try await video(at: copied, suggestedName: original)
    }
  }

  /// Photos in a format other clients may not show (HEIC) are sent as JPEG.
  private func image(at url: URL, suggestedName: String?) throws -> StagedItem {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
      throw ShareError(message: "not an image")
    }
    var file = url
    var type = UTType(filenameExtension: url.pathExtension) ?? .jpeg
    let portable: [UTType] = [.jpeg, .png, .gif, .webP]
    if !portable.contains(where: { type.conforms(to: $0) }) {
      let jpeg = url.deletingPathExtension().appendingPathExtension("jpg")
      guard let dest = CGImageDestinationCreateWithURL(jpeg as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
      else { throw ShareError(message: "can't convert") }
      CGImageDestinationAddImageFromSource(dest, source, 0, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
      guard CGImageDestinationFinalize(dest) else { throw ShareError(message: "can't convert") }
      try? FileManager.default.removeItem(at: url)
      file = jpeg
      type = .jpeg
    }
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    var width = props[kCGImagePropertyPixelWidth] as? Int
    var height = props[kCGImagePropertyPixelHeight] as? Int
    // Orientations 5 to 8 turn the picture on its side.
    if let orientation = props[kCGImagePropertyOrientation] as? Int, (5...8).contains(orientation) {
      swap(&width, &height)
    }
    return StagedItem(
      kind: .image, url: file, mimeType: type.preferredMIMEType ?? "image/jpeg",
      fileName: Self.name(suggestedName, file: file), width: width, height: height, durationMs: nil,
      transactionId: Self.transactionId())
  }

  private func video(at url: URL, suggestedName: String?) async throws -> StagedItem {
    let asset = AVURLAsset(url: url)
    var width: Int?
    var height: Int?
    if let track = try? await asset.loadTracks(withMediaType: .video).first,
      let loaded = try? await track.load(.naturalSize, .preferredTransform)
    {
      let shown = loaded.0.applying(loaded.1)
      width = Int(abs(shown.width).rounded())
      height = Int(abs(shown.height).rounded())
    }
    let duration = (try? await asset.load(.duration)).map { Int(($0.seconds * 1000).rounded()) }
    let type = UTType(filenameExtension: url.pathExtension) ?? .quickTimeMovie
    return StagedItem(
      kind: .video, url: url, mimeType: type.preferredMIMEType ?? "video/quicktime",
      fileName: Self.name(suggestedName, file: url), width: width, height: height,
      durationMs: duration.flatMap { $0 > 0 ? $0 : nil }, transactionId: Self.transactionId())
  }

  private static func name(_ suggested: String?, file: URL) -> String {
    guard let suggested, !suggested.isEmpty else { return file.lastPathComponent }
    let base = (suggested as NSString).deletingPathExtension
    return "\(base).\(file.pathExtension)"
  }

  /// Unique per item and per device: the server treats a repeat with the
  /// same ID as the same message.
  private static func transactionId() -> String { "share-\(UUID().uuidString)" }

  func cleanUp() {
    try? FileManager.default.removeItem(at: directory)
  }
}

/// The provider's load under way, which a cancel that comes before or after
/// it starts stops.
private final class LoadProgress: @unchecked Sendable {
  private let lock = NSLock()
  private var progress: Progress?
  private var cancelled = false

  var isCancelled: Bool { lock.withLock { cancelled } }

  func set(_ progress: Progress) {
    let cancelNow = lock.withLock {
      self.progress = progress
      return cancelled
    }
    if cancelNow { progress.cancel() }
  }

  func cancel() {
    let progress = lock.withLock {
      cancelled = true
      return self.progress
    }
    progress?.cancel()
  }
}
