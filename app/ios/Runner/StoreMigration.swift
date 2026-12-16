import Foundation

/// Moves the Matrix store into the App Group, where the Share extension can
/// open it, on the first launch that can. Runs before Flutter starts, so the
/// store is closed. The search index stays where it is.
///
/// The store is copied, checked and only then put in place; the old one is
/// kept as a backup. If anything fails, the copy is removed and the app
/// carries on with the old store, so the session still restores (a missing
/// store would sign the device out).
enum StoreMigration {
  /// The environment variable the core reads the store's path from.
  static let environmentKey = "SB_MATRIX_STORE_DIR"
  static let backupName = "matrix.backup-before-app-group"

  enum Outcome: Equatable {
    /// No App Group in this build: the store stays put.
    case unavailable
    /// The store was in the group already, or there was none to move.
    case ready
    case migrated
    case failed(String)
  }

  /// Moves the store if it needs to and tells the core where it is.
  @discardableResult
  static func prepare(
    supportDir: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
    groupStore: URL? = AppGroup.matrixStore
  ) -> Outcome {
    guard let supportDir, let groupStore else {
      unsetenv(environmentKey)
      lastOutcome = .unavailable
      return .unavailable
    }
    let outcome = migrate(from: supportDir.appendingPathComponent("matrix", isDirectory: true), to: groupStore)
    switch outcome {
    case .ready, .migrated:
      setenv(environmentKey, groupStore.path, 1)
    case .unavailable, .failed:
      unsetenv(environmentKey)
    }
    lastOutcome = outcome
    return outcome
  }

  /// What `prepare` did at this launch.
  private(set) static var lastOutcome: Outcome = .unavailable

  /// Whether the core is using the group's store, which is what the
  /// extension opens.
  static var usesGroupStore: Bool {
    lastOutcome == .ready || lastOutcome == .migrated
  }

  static func migrate(from old: URL, to new: URL, fileManager fm: FileManager = .default) -> Outcome {
    if fm.fileExists(atPath: new.path) { return .ready }
    // Nothing to move: a new sign-in creates the store in the group.
    guard fm.fileExists(atPath: old.path) else { return .ready }
    let incoming = new.deletingLastPathComponent().appendingPathComponent("matrix.incoming", isDirectory: true)
    do {
      try? fm.removeItem(at: incoming)
      try fm.createDirectory(at: incoming.deletingLastPathComponent(), withIntermediateDirectories: true)
      try fm.copyItem(at: old, to: incoming)
      try verify(copy: incoming, of: old, fileManager: fm)
      try fm.moveItem(at: incoming, to: new)
      let backup = old.deletingLastPathComponent().appendingPathComponent(backupName, isDirectory: true)
      try? fm.removeItem(at: backup)
      try fm.moveItem(at: old, to: backup)
      return .migrated
    } catch {
      try? fm.removeItem(at: incoming)
      // Moved, but the backup couldn't be made: the old store still lies
      // where it was, untouched, and the group's copy is the one in use.
      if fm.fileExists(atPath: new.path) { return .migrated }
      return .failed("\(error)")
    }
  }

  struct Mismatch: Error, CustomStringConvertible {
    let description: String
  }

  /// Every file of the original is in the copy with the same bytes.
  static func verify(copy: URL, of original: URL, fileManager fm: FileManager = .default) throws {
    // The enumerator's own relative paths: the URLs it gives can spell the
    // directory differently (/private/var for /var), so cutting the
    // original's path off them can land on the wrong name.
    guard let files = fm.enumerator(atPath: original.path) else {
      throw Mismatch(description: "can't list \(original.path)")
    }
    for case let relative as String in files {
      guard files.fileAttributes?[.type] as? FileAttributeType == .typeRegular else { continue }
      let file = original.appendingPathComponent(relative)
      let copied = copy.appendingPathComponent(relative)
      guard fm.contentsEqual(atPath: file.path, andPath: copied.path) else {
        throw Mismatch(description: "\(relative) differs in the copy")
      }
    }
  }
}
