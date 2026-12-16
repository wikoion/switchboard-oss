import XCTest

@testable import Runner

/// The move of the Matrix store into the App Group, on plain directories.
final class StoreMigrationTests: XCTestCase {
  private var root: URL!
  private var support: URL!
  private var group: URL!
  private let fm = FileManager.default

  override func setUpWithError() throws {
    root = fm.temporaryDirectory.appendingPathComponent("store-migration-\(UUID().uuidString)")
    support = root.appendingPathComponent("support")
    group = root.appendingPathComponent("group")
    try fm.createDirectory(at: support.appendingPathComponent("matrix"), withIntermediateDirectories: true)
    try fm.createDirectory(at: group, withIntermediateDirectories: true)
    try Data("crypto".utf8).write(to: support.appendingPathComponent("matrix/matrix-sdk-crypto.sqlite3"))
    try Data("state".utf8).write(to: support.appendingPathComponent("matrix/matrix-sdk-state.sqlite3"))
    try Data("wal".utf8).write(to: support.appendingPathComponent("matrix/matrix-sdk-state.sqlite3-wal"))
  }

  override func tearDownWithError() throws {
    try? fm.removeItem(at: root)
    unsetenv(StoreMigration.environmentKey)
  }

  private var oldStore: URL { support.appendingPathComponent("matrix") }
  private var newStore: URL { group.appendingPathComponent("matrix") }
  private var backup: URL { support.appendingPathComponent(StoreMigration.backupName) }

  func testMovesTheStoreAndKeepsABackup() throws {
    XCTAssertEqual(StoreMigration.migrate(from: oldStore, to: newStore), .migrated)
    XCTAssertEqual(try String(contentsOf: newStore.appendingPathComponent("matrix-sdk-crypto.sqlite3")), "crypto")
    XCTAssertEqual(try String(contentsOf: newStore.appendingPathComponent("matrix-sdk-state.sqlite3-wal")), "wal")
    XCTAssertFalse(fm.fileExists(atPath: oldStore.path))
    XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent("matrix-sdk-state.sqlite3")), "state")
    XCTAssertFalse(fm.fileExists(atPath: group.appendingPathComponent("matrix.incoming").path))
  }

  func testAStoreAlreadyInTheGroupIsLeftAlone() throws {
    try fm.createDirectory(at: newStore, withIntermediateDirectories: true)
    XCTAssertEqual(StoreMigration.migrate(from: oldStore, to: newStore), .ready)
    XCTAssertTrue(fm.fileExists(atPath: oldStore.appendingPathComponent("matrix-sdk-crypto.sqlite3").path))
  }

  func testNoStoreMeansNothingToMove() throws {
    try fm.removeItem(at: oldStore)
    XCTAssertEqual(StoreMigration.migrate(from: oldStore, to: newStore), .ready)
    XCTAssertFalse(fm.fileExists(atPath: newStore.path))
  }

  func testAFailedCopyLeavesTheOldStoreInUse() throws {
    // The group can't be written: the copy fails.
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: group.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: group.path) }
    guard case .failed = StoreMigration.migrate(from: oldStore, to: newStore) else {
      return XCTFail("expected a failure")
    }
    XCTAssertTrue(fm.fileExists(atPath: oldStore.appendingPathComponent("matrix-sdk-crypto.sqlite3").path))
    XCTAssertFalse(fm.fileExists(atPath: newStore.path))
    XCTAssertFalse(fm.fileExists(atPath: backup.path))
  }

  func testVerifyCatchesADifferingCopy() throws {
    let copy = root.appendingPathComponent("copy")
    try fm.copyItem(at: oldStore, to: copy)
    XCTAssertNoThrow(try StoreMigration.verify(copy: copy, of: oldStore))
    try Data("changed".utf8).write(to: copy.appendingPathComponent("matrix-sdk-crypto.sqlite3"))
    XCTAssertThrowsError(try StoreMigration.verify(copy: copy, of: oldStore))
  }

  func testVerifyComparesNestedFiles() throws {
    try fm.createDirectory(at: oldStore.appendingPathComponent("media"), withIntermediateDirectories: true)
    try Data("blob".utf8).write(to: oldStore.appendingPathComponent("media/a"))
    let copy = root.appendingPathComponent("copy")
    try fm.copyItem(at: oldStore, to: copy)
    XCTAssertNoThrow(try StoreMigration.verify(copy: copy, of: oldStore))
    try Data("other".utf8).write(to: copy.appendingPathComponent("media/a"))
    XCTAssertThrowsError(try StoreMigration.verify(copy: copy, of: oldStore))
  }

  /// The temporary directory is /var/folders/..., a symlink to
  /// /private/var/folders/...: the original spelled one way and its files
  /// enumerated the other must still line up.
  func testVerifyMatchesAcrossTheVarSymlink() throws {
    let real = oldStore.resolvingSymlinksInPath()
    let spelledShort = URL(fileURLWithPath: real.path.replacingOccurrences(of: "/private/var/", with: "/var/"))
    let spelledLong = URL(fileURLWithPath: spelledShort.path.replacingOccurrences(of: "/var/", with: "/private/var/"))
    let copy = root.appendingPathComponent("copy")
    try fm.copyItem(at: oldStore, to: copy)
    XCTAssertNoThrow(try StoreMigration.verify(copy: copy, of: spelledShort))
    XCTAssertNoThrow(try StoreMigration.verify(copy: copy, of: spelledLong))
  }

  func testPrepareTellsTheCoreWhereTheStoreIs() {
    XCTAssertEqual(StoreMigration.prepare(supportDir: support, groupStore: newStore), .migrated)
    XCTAssertEqual(ProcessInfo.processInfo.environment[StoreMigration.environmentKey], newStore.path)
    XCTAssertTrue(StoreMigration.usesGroupStore)
  }

  func testWithoutAGroupTheCoreKeepsItsStore() {
    XCTAssertEqual(StoreMigration.prepare(supportDir: support, groupStore: nil), .unavailable)
    XCTAssertNil(ProcessInfo.processInfo.environment[StoreMigration.environmentKey])
    XCTAssertFalse(StoreMigration.usesGroupStore)
  }
}
