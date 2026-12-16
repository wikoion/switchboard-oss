// Opens the newest photo and the newest video in the Simulator's Photos app,
// as a person would after saving them from Switchboard, and checks that the
// photo opens and the video plays. check-photos-app.sh runs it; each step's
// screenshot and accessibility tree go to $PHOTOS_CHECK_OUT.
import XCTest

final class PhotosAppCheckUITests: XCTestCase {
  private let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
  private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
  private let out = ProcessInfo.processInfo.environment["PHOTOS_CHECK_OUT"] ?? NSTemporaryDirectory()
  private var step = 0

  override func setUp() {
    continueAfterFailure = false
  }

  func testOpenNewestPhotoAndPlayNewestVideo() throws {
    launchPhotos()
    record("library")

    let photo = try newestItem("Photo")
    log("opening \(photo.label)")
    tapCenter(photo)
    sleep(2)
    record("photo")
    // The photo's own view: the item, not the grid, fills the screen.
    let shown = photos.descendants(matching: .any).matching(labelBeginsWith("Photo,")).allElementsBoundByIndex
      .filter { $0.exists && $0.frame.width > 300 }
    log("photo view: \(shown.map { "\($0.label) \($0.frame)" })")
    showInfo("photo-info")

    launchPhotos()
    let video = try newestItem("Video")
    log("opening \(video.label)")
    tapCenter(video)
    sleep(1)
    record("video")
    let play = photos.buttons["Play"]
    if play.exists && play.isHittable {
      log("tapping Play")
      play.tap()
    }
    // Watch the playback: the frames on screen change while it runs.
    // Only the middle of the screen, where the video is: the status bar's
    // clock changing must not count as playback.
    var frames: [Data] = []
    var sawPause = false
    for i in 0..<6 {
      usleep(400_000)
      sawPause = sawPause || photos.buttons["Pause"].exists
      let shot = XCUIScreen.main.screenshot()
      frames.append(middle(of: shot))
      save(shot.pngRepresentation, "video-playing-\(i)")
    }
    record("video-after")
    let distinct = Set(frames).count
    log("video: Pause button seen: \(sawPause); the video area changed across \(distinct) of \(frames.count) screenshots")
    showInfo("video-info")
    XCTAssertGreaterThan(distinct, 1, "the video's frames never changed on screen")
  }

  // MARK: - Steps

  private func launchPhotos() {
    photos.terminate()
    photos.launch()
    XCTAssertTrue(photos.wait(for: .runningForeground, timeout: 30))
    sleep(3)
    // First launch shows a "What's New" sheet, and the system asks whether
    // Photos may send notifications.
    for _ in 0..<8 {
      let inPhotos = ["Continue", "Get Started", "Not Now", "OK", "Done", "Close"].map { photos.buttons[$0] }
      let fromSystem = ["Don’t Allow", "Don't Allow"].map { springboard.buttons[$0] }
      guard let button = (fromSystem + inPhotos).first(where: { $0.exists && $0.isHittable }) else { break }
      log("dismissing \(button.label)")
      button.tap()
      sleep(2)
    }
  }

  /// The grid item of [kind] ("Photo" or "Video") nearest the end of the
  /// library: the newest one.
  private func newestItem(_ kind: String) throws -> XCUIElement {
    let items = photos.descendants(matching: .any).matching(labelBeginsWith("\(kind),")).allElementsBoundByIndex
      .filter { $0.exists && !$0.frame.isEmpty }
    log("\(kind) items: \(items.map { "\($0.label) \($0.frame)" })")
    let newest = items.max(by: { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) })
    if newest == nil { record("no-\(kind.lowercased())") }
    return try XCTUnwrap(newest, "no \(kind) in the Photos library grid")
  }

  /// Swipes the open item up to show its details (file name, size).
  private func showInfo(_ name: String) {
    let info = photos.buttons["Info"]
    if info.exists && info.isHittable {
      info.tap()
    } else {
      photos.swipeUp()
    }
    sleep(2)
    record(name)
    let texts = photos.staticTexts.allElementsBoundByIndex.filter { $0.exists }.map { $0.label }
    log("\(name): \(texts)")
  }

  /// Photos' grid cells don't report themselves hittable; tap where they are.
  private func tapCenter(_ element: XCUIElement) {
    element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
  }

  /// The middle band of a screenshot, full width less the edges.
  private func middle(of shot: XCUIScreenshot) -> Data {
    guard let image = shot.image.cgImage else { return shot.pngRepresentation }
    let w = CGFloat(image.width), h = CGFloat(image.height)
    let band = CGRect(x: w * 0.05, y: h * 0.36, width: w * 0.9, height: h * 0.28)
    guard let crop = image.cropping(to: band), let png = UIImage(cgImage: crop).pngData() else { return Data() }
    return png
  }

  // MARK: - Evidence

  private func labelBeginsWith(_ prefix: String) -> NSPredicate {
    NSPredicate(format: "label BEGINSWITH %@", prefix)
  }

  private func record(_ name: String) {
    save(XCUIScreen.main.screenshot().pngRepresentation, name)
    try? photos.debugDescription.write(toFile: path(name, "txt"), atomically: true, encoding: .utf8)
  }

  private func save(_ png: Data, _ name: String) {
    try? png.write(to: URL(fileURLWithPath: path(name, "png")))
  }

  private func path(_ name: String, _ ext: String) -> String {
    if ext == "png" { step += 1 }
    return (out as NSString).appendingPathComponent(String(format: "%02d-%@.%@", step, name, ext))
  }

  private func log(_ message: String) {
    print("photos-app-check: \(message)")
  }
}
