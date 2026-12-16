import Foundation

/// A chat the chooser lists.
struct ShareChat: Decodable, Equatable {
  let roomId: String
  let name: String
  let encrypted: Bool
  /// Why the chat can't take this selection; nil when it can.
  let unavailable: String?

  enum CodingKeys: String, CodingKey {
    case roomId = "room_id"
    case name, encrypted, unavailable
  }
}

/// What happened to one item, by its transaction ID.
struct ShareItemResult: Decodable, Equatable {
  let transactionId: String
  let eventId: String?
  let error: String?

  enum CodingKeys: String, CodingKey {
    case transactionId = "transaction_id"
    case eventId = "event_id"
    case error
  }
}

/// An error the core gave, worded for the person sharing.
struct ShareError: Error, LocalizedError {
  let message: String
  var errorDescription: String? { message }

  static let notSetUp = ShareError(message: "Open Switchboard once to set up sharing, then try again.")
}

/// Where each item of a share stands, across tries: an item the server
/// took stays sent when a retry of the others fails again.
struct ShareProgress {
  let items: [StagedItem]
  private(set) var eventIds: [String: String] = [:]
  private(set) var errors: [String: String] = [:]

  init(items: [StagedItem]) { self.items = items }

  /// The items still to send.
  var pending: [StagedItem] { items.filter { eventIds[$0.transactionId] == nil } }
  var sent: [StagedItem] { items.filter { eventIds[$0.transactionId] != nil } }

  mutating func record(_ results: [ShareItemResult]) {
    for result in results {
      if let eventId = result.eventId {
        eventIds[result.transactionId] = eventId
        errors[result.transactionId] = nil
      } else {
        errors[result.transactionId] = result.error ?? "not sent"
      }
    }
  }

  /// A send that failed as a whole: every item it carried is unsent.
  mutating func recordFailure(of attempted: [StagedItem], _ message: String) {
    for item in attempted where eventIds[item.transactionId] == nil {
      errors[item.transactionId] = message
    }
  }

  /// One line per item, in the order shared: "Photo 1: sent",
  /// "Video 1: <why not>".
  var lines: [String] {
    items.map { item in
      eventIds[item.transactionId] != nil
        ? "\(item.label): sent" : "\(item.label): \(errors[item.transactionId] ?? "not sent")"
    }
  }
}

/// The core's share calls: blocking, so call them off the main thread.
enum ShareCore {
  /// The chats, each checked against every staged item's type and size.
  static func chats(items: [StagedItem]) throws -> [ShareChat] {
    var request = try credentials()
    request["items"] = items.map(\.request)
    return try call(sb_share_chats, request)
  }

  static func send(roomId: String, items: [StagedItem]) throws -> [ShareItemResult] {
    var request = try credentials()
    request["room_id"] = roomId
    request["items"] = items.map(\.request)
    return try call(sb_share_send, request)
  }

  private static func credentials() throws -> [String: Any] {
    guard let credentials = ShareCredentials.load() else { throw ShareError.notSetUp }
    return credentials
  }

  private struct Answer<T: Decodable>: Decodable {
    let ok: T?
    let error: String?
  }

  private static func call<T: Decodable>(
    _ function: (UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?,
    _ request: [String: Any]
  ) throws -> T {
    let data = try JSONSerialization.data(withJSONObject: request)
    let text = String(decoding: data, as: UTF8.self)
    guard let answer = text.withCString({ function($0) }) else {
      throw ShareError(message: "Switchboard didn't answer.")
    }
    defer { sb_share_free(answer) }
    let decoded = try JSONDecoder().decode(Answer<T>.self, from: Data(String(cString: answer).utf8))
    if let ok = decoded.ok { return ok }
    throw ShareError(message: decoded.error ?? "Something went wrong.")
  }
}
