import XCTest

/// Drives the system share sheet into Switchboard's Share extension, for
/// app/tool/test-incoming-media-share-ios.sh, which adds a video to the
/// Simulator's photo library (it ships sample photos), the demo chats
/// ("Share plain", "Share encrypted", ...) and checks on the server what each
/// test sent. Not part of the normal test run: it needs that setup.
///
/// Each share test leaves Switchboard closed; the extension runs on its
/// own. Two tests drive Switchboard itself: after the upgrade, that it reads
/// the encrypted chat's history; after the shares, that it syncs again once
/// brought back from the background.
final class ShareSheetUITests: XCTestCase {
  let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
  let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
  let switchboard = XCUIApplication(bundleIdentifier: "com.richarddraycott.switchboard")

  override func setUp() {
    continueAfterFailure = false
    // Switchboard terminated: the extension has to restore the session
    // itself.
    switchboard.terminate()
  }

  override func tearDown() {
    let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    shot.lifetime = .keepAlways
    add(shot)
  }

  /// Only the photo: every chat that can take photos is offered; the
  /// invitation and the read-only chat are listed but can't be chosen.
  /// Cancelling at the confirmation and then in the chooser sends nothing.
  func testCancelSendsNothing() {
    openSwitchboard(from: photos, selecting: ["Photo"])
    let sheet = waitForChooser(in: photos)
    assertUnavailable("Share invite", in: sheet)
    assertUnavailable("Share readonly", in: sheet)
    // Checked per file: the sample photo is a JPEG of more than 1 KB and
    // wider than 64 pixels.
    assertUnavailable("Share pngonly", in: sheet)
    assertUnavailable("Share small", in: sheet)
    assertUnavailable("Share narrow", in: sheet)
    assertAvailable("Share photos", in: sheet)
    // Its video limit doesn't touch a photo.
    assertAvailable("Share short", in: sheet)
    sheet.cells.containing(.staticText, identifier: "Share plain").firstMatch.tap()
    let alert = photos.alerts.firstMatch
    XCTAssertTrue(alert.waitForExistence(timeout: 10))
    alert.buttons["Cancel"].tap()
    photos.buttons["share.cancel"].firstMatch.tap()
    XCTAssertTrue(waitGone(sheet), "the extension closed")
  }

  /// The photo to the plain chat.
  func testSendPhoto() {
    openSwitchboard(from: photos, selecting: ["Photo"])
    send(to: "Share plain", in: waitForChooser(in: photos))
  }

  /// The photo and the video together: the photos-only chat and the one
  /// whose videos can't be that long are greyed out, and both go to the
  /// encrypted chat.
  func testSendMixedToEncrypted() {
    openSwitchboard(from: photos, selecting: ["Photo", "Video"])
    let sheet = waitForChooser(in: photos)
    assertUnavailable("Share photos", in: sheet)
    // The fixture video is longer than the chat's limit of none.
    assertUnavailable("Share short", in: sheet)
    send(to: "Share encrypted", in: sheet)
  }

  /// The video alone, from the Files app (the script puts it in On My
  /// iPhone), to the plain chat.
  func testSendVideoFromFiles() {
    files.launch()
    dismissWelcome(in: files)
    let browse = files.tabBars.buttons["Browse"]
    if browse.waitForExistence(timeout: 10) { browse.tap() }
    let onDevice = files.staticTexts["On My iPhone"].firstMatch
    if onDevice.waitForExistence(timeout: 10) { onDevice.tap() }
    let video = files.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'share-video'")).firstMatch
    XCTAssertTrue(video.waitForExistence(timeout: 20), "the fixture video is in Files")
    video.press(forDuration: 1.2)
    let share = files.buttons["Share"].firstMatch
    XCTAssertTrue(share.waitForExistence(timeout: 10))
    share.tap()
    tapSwitchboard(in: files)
    send(to: "Share plain", in: waitForChooser(in: files))
  }

  /// After the upgrade: Switchboard opens signed in, and the encrypted
  /// chat shows the message the contact sent before it, decrypted.
  func testHistoryAfterUpgrade() {
    switchboard.launch()
    dismissSystemPrompt()
    let chat = element(labelContains: "Share encrypted", in: switchboard)
    XCTAssertTrue(chat.waitForExistence(timeout: 120), "the chat list shows the encrypted chat")
    chat.tap()
    // The message in the chat itself, not the list's preview (whose label
    // has the chat's name in it too).
    let message = switchboard.descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS 'Before the upgrade' AND NOT (label CONTAINS 'Share encrypted')"))
      .firstMatch
    XCTAssertTrue(message.waitForExistence(timeout: 60), "the message from before the upgrade reads in the chat")
  }

  /// After the shares: Switchboard goes to the background (where it stops
  /// sync so the extension can take the store), a message arrives
  /// meanwhile, and it shows once Switchboard is in the foreground again.
  /// The script passes the server and chat through TEST_RUNNER_SB_SHARE_*.
  func testResumesAfterBackground() throws {
    let env = ProcessInfo.processInfo.environment
    guard let server = env["SB_SHARE_HS"], let token = env["SB_SHARE_AS_TOKEN"],
      let room = env["SB_SHARE_ROOM"], let sender = env["SB_SHARE_SENDER"]
    else { return XCTFail("SB_SHARE_HS, _AS_TOKEN, _ROOM and _SENDER are needed") }
    switchboard.launch()
    dismissSystemPrompt()
    XCTAssertTrue(
      element(labelContains: "Share plain", in: switchboard).waitForExistence(timeout: 120), "the chat list is up")

    XCUIDevice.shared.press(.home)
    let backgrounded = expectation(
      for: NSPredicate(format: "state == %d OR state == %d",
                       XCUIApplication.State.runningBackground.rawValue,
                       XCUIApplication.State.runningBackgroundSuspended.rawValue),
      evaluatedWith: switchboard)
    wait(for: [backgrounded], timeout: 20)
    // Long enough for the lifecycle's stop to go through.
    Thread.sleep(forTimeInterval: 5)
    let text = "Back from the background \(UUID().uuidString.prefix(8))"
    try post(text, to: room, as: sender, server: server, token: token)

    switchboard.activate()
    let arrived = element(labelContains: text, in: switchboard)
    XCTAssertTrue(arrived.waitForExistence(timeout: 90), "the message sent while it was away shows")
  }

  // MARK: - Steps

  private func element(labelContains text: String, in app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
  }

  /// SpringBoard's notification permission prompt, if it's up.
  private func dismissSystemPrompt() {
    let prompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
    if prompt.waitForExistence(timeout: 5) {
      let refuse = prompt.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch
      (refuse.exists ? refuse : prompt.buttons.firstMatch).tap()
    }
  }

  /// Sends `text` to `room` as `sender`, through the demo backend's
  /// appservice.
  private func post(_ text: String, to room: String, as sender: String, server: String, token: String) throws {
    var path = URLComponents(string: server)!
    let txn = UUID().uuidString
    let encodedRoom = room.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
    path.percentEncodedPath = "/_matrix/client/v3/rooms/\(encodedRoom)/send/m.room.message/\(txn)"
    path.queryItems = [URLQueryItem(name: "user_id", value: sender)]
    var request = URLRequest(url: path.url!)
    request.httpMethod = "PUT"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: ["msgtype": "m.text", "body": text])
    let done = expectation(description: "sent")
    var status = 0
    URLSession.shared.dataTask(with: request) { _, response, _ in
      status = (response as? HTTPURLResponse)?.statusCode ?? 0
      done.fulfill()
    }.resume()
    wait(for: [done], timeout: 30)
    XCTAssertEqual(status, 200, "the server took the message")
  }

  /// Selects the newest item of each kind in Photos' library and shares
  /// them to Switchboard.
  private func openSwitchboard(from app: XCUIApplication, selecting kinds: [String]) {
    app.launch()
    dismissWelcome(in: app)
    let library = app.buttons["Library"].firstMatch
    if library.waitForExistence(timeout: 10) { library.tap() }
    let select = app.buttons["Select"].firstMatch
    XCTAssertTrue(select.waitForExistence(timeout: 20), "Photos shows its library")
    select.tap()
    for kind in kinds {
      // Grid items are images labelled "Photo, 30 November, 20:09" or
      // "Video, one second, ..." and aren't hittable: tap where they are.
      let item = app.images.matching(NSPredicate(format: "label BEGINSWITH %@", kind)).firstMatch
      XCTAssertTrue(item.waitForExistence(timeout: 20), "a \(kind) in the library")
      item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }
    let share = app.buttons["Share"].firstMatch
    XCTAssertTrue(share.waitForExistence(timeout: 10))
    share.tap()
    tapSwitchboard(in: app)
  }

  /// A fresh Simulator's Photos (iOS 26) opens on "What's New in Photos",
  /// covering the library until it's dismissed, and then SpringBoard asks
  /// whether it may send notifications.
  private func dismissWelcome(in app: XCUIApplication) {
    let proceed = app.buttons["Continue"].firstMatch
    if proceed.waitForExistence(timeout: 5) && proceed.isHittable { proceed.tap() }
    let prompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
    if prompt.waitForExistence(timeout: 3) {
      let refuse = prompt.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch
      (refuse.exists ? refuse : prompt.buttons.firstMatch).tap()
    }
  }

  private func tapSwitchboard(in app: XCUIApplication) {
    let target = app.descendants(matching: .any).matching(identifier: "Switchboard")
      .matching(NSPredicate(format: "elementType == %d OR elementType == %d",
                            XCUIElement.ElementType.cell.rawValue, XCUIElement.ElementType.button.rawValue))
      .firstMatch
    if !target.waitForExistence(timeout: 15) {
      // Not in the first row of apps: it's under More.
      app.buttons["More"].firstMatch.tap()
      let row = app.cells.containing(.staticText, identifier: "Switchboard").firstMatch
      XCTAssertTrue(row.waitForExistence(timeout: 10), "Switchboard is in the share sheet")
      row.tap()
      return
    }
    target.tap()
  }

  private func waitForChooser(in app: XCUIApplication) -> XCUIElement {
    let table = app.tables["share.chats"].firstMatch
    XCTAssertTrue(table.waitForExistence(timeout: 30), "the chooser opened")
    // Chats come once the extension has restored the session and checked
    // the rooms.
    let chat = table.cells.matching(identifier: "share.chat").firstMatch
    if !chat.waitForExistence(timeout: 90) {
      let message = table.cells.matching(identifier: "share.message").firstMatch.label
      XCTFail("no chats listed: \(message)")
    }
    return table
  }

  private func row(_ name: String, in sheet: XCUIElement) -> XCUIElement {
    let row = sheet.cells.containing(.staticText, identifier: name).firstMatch
    if !row.exists { sheet.swipeUp() }
    XCTAssertTrue(row.waitForExistence(timeout: 10), "\(name) is listed")
    return row
  }

  private func assertUnavailable(_ name: String, in sheet: XCUIElement) {
    let row = row(name, in: sheet)
    XCTAssertFalse(row.isEnabled, "\(name) is greyed out")
    row.tap()
    XCTAssertFalse(photos.alerts.firstMatch.waitForExistence(timeout: 2), "\(name) can't be chosen")
    XCTAssertFalse(files.alerts.firstMatch.exists, "\(name) can't be chosen")
  }

  private func assertAvailable(_ name: String, in sheet: XCUIElement) {
    XCTAssertTrue(row(name, in: sheet).isEnabled)
  }

  private func send(to name: String, in sheet: XCUIElement) {
    row(name, in: sheet).tap()
    let host = photos.state == .runningForeground ? photos : files
    let alert = host.alerts.firstMatch
    XCTAssertTrue(alert.waitForExistence(timeout: 10), "asked before sending")
    alert.buttons["Send"].tap()
    // Done once the extension closes itself after "Sent".
    XCTAssertTrue(waitGone(sheet, timeout: 180), "the extension finished: \(messages(in: sheet))")
  }

  private func messages(in sheet: XCUIElement) -> String {
    guard sheet.exists else { return "" }
    return sheet.cells.matching(identifier: "share.message").allElementsBoundByIndex.map(\.label)
      .joined(separator: " | ")
  }

  private func waitGone(_ element: XCUIElement, timeout: TimeInterval = 20) -> Bool {
    let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: element)
    return XCTWaiter.wait(for: [gone], timeout: timeout) == .completed
  }
}
