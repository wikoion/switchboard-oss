import UIKit
import UniformTypeIdentifiers

/// Switchboard in the share sheet: copies the shared photos and videos, lists
/// the chats that can take all of them, asks before sending, sends them one
/// at a time and says which were sent. Runs without the app: the core
/// restores the app's device from what the app published (`ShareCredentials`).
final class ShareViewController: UIViewController {
  private let stager = MediaStager()
  private var providers: [NSItemProvider] = []
  private var staging: Task<[Result<StagedItem, ShareError>], Never>?
  private let chooser = ChooserViewController()
  private var finished = false
  /// What was staged, and where each item stands across tries.
  private var progress = ShareProgress(items: [])
  /// Items that couldn't be staged, as lines for the person.
  private var unreadable: [String] = []

  override func viewDidLoad() {
    super.viewDidLoad()
    let nav = UINavigationController(rootViewController: chooser)
    addChild(nav)
    nav.view.frame = view.bounds
    nav.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(nav.view)
    nav.didMove(toParent: self)

    chooser.onCancel = { [weak self] in self?.cancel() }
    chooser.onChoose = { [weak self] chat in self?.confirm(chat) }

    providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
      .flatMap { $0.attachments ?? [] }
      .filter { MediaStager.kind(of: $0) != nil }
    chooser.summary = Self.describe(providers.compactMap(MediaStager.kind(of:)))
    guard !providers.isEmpty else {
      chooser.show(message: "Only photos and videos can be shared to Switchboard.")
      return
    }
    // Copy the files while their providers' URLs are valid, then check the
    // chats against what was copied: each file's type and size.
    let providers = providers
    let stager = stager
    let staging = Task { await stager.stage(providers) }
    self.staging = staging
    chooser.showLoading()
    Task { [weak self] in
      let staged = await staging.value
      guard let self, !self.finished else { return }
      self.progress = ShareProgress(items: staged.compactMap { try? $0.get() })
      self.unreadable = staged.compactMap { result -> String? in
        if case .failure(let e) = result { return e.message }
        return nil
      }
      let items = self.progress.items
      guard !items.isEmpty else {
        self.chooser.show(message: (["Nothing could be read to send."] + self.unreadable).joined(separator: "\n"))
        return
      }
      let result = await Task.detached { Result { try ShareCore.chats(items: items) } }.value
      guard !self.finished else { return }
      switch result {
      case .success(let chats): self.chooser.show(chats: chats, notes: self.unreadable)
      case .failure(let error): self.chooser.show(message: Self.explain(error))
      }
    }
  }

  /// "2 photos and a video"
  static func describe(_ kinds: [StagedItem.Kind]) -> String {
    let photos = kinds.filter { $0 == .image }.count
    let videos = kinds.filter { $0 == .video }.count
    func count(_ n: Int, _ one: String, _ many: String) -> String? {
      n == 0 ? nil : n == 1 ? "1 \(one)" : "\(n) \(many)"
    }
    return [count(photos, "photo", "photos"), count(videos, "video", "videos")].compactMap { $0 }
      .joined(separator: " and ")
  }

  private static func explain(_ error: Error) -> String {
    let message = (error as? ShareError)?.message ?? error.localizedDescription
    return "Sending isn't available: \(message)"
  }

  private func confirm(_ chat: ShareChat) {
    let alert = UIAlertController(
      title: "Send to \(chat.name)?", message: chooser.summary, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
    alert.addAction(UIAlertAction(title: "Send", style: .default) { [weak self] _ in self?.send(to: chat) })
    present(alert, animated: true)
  }

  private func send(to chat: ShareChat) {
    chooser.showSending(to: chat.name)
    Task { [weak self] in await self?.deliver(to: chat) }
  }

  /// Sends the items not yet sent and shows where every item of the share
  /// stands. Sending again reuses each item's transaction ID, so items the
  /// server already took aren't posted twice, and they stay listed as sent.
  private func deliver(to chat: ShareChat) async {
    let pending = progress.pending
    let result = await Task.detached { Result { try ShareCore.send(roomId: chat.roomId, items: pending) } }.value
    var lines: [String] = []
    switch result {
    case .failure(let error):
      progress.recordFailure(of: pending, "not sent")
      lines.append(Self.explain(error))
    case .success(let results):
      progress.record(results)
    }
    if progress.pending.isEmpty && unreadable.isEmpty {
      chooser.showDone(sent: progress.sent.count)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.finish() }
      return
    }
    chooser.showResults(
      lines: lines + progress.lines + unreadable,
      retry: progress.pending.isEmpty ? nil : { [weak self] in self?.send(to: chat) },
      done: { [weak self] in self?.finish() })
  }

  /// Stops the staging under way, removes what it copied, and only then
  /// ends the request, so nothing is left behind when iOS ends the
  /// extension.
  private func cancel() {
    guard !finished else { return }
    finished = true
    chooser.show(message: "Cancelling…")
    staging?.cancel()
    Task { [weak self, stager, staging] in
      _ = await staging?.value
      stager.cleanUp()
      self?.extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }
  }

  private func finish() {
    guard !finished else { return }
    finished = true
    stager.cleanUp()
    extensionContext?.completeRequest(returningItems: nil)
  }
}

/// The chat list and the states around it: loading, an explanation,
/// sending, and the results.
final class ChooserViewController: UITableViewController {
  var onCancel: () -> Void = {}
  var onChoose: (ShareChat) -> Void = { _ in }
  var summary = ""

  private var chats: [ShareChat] = []
  private var lines: [String] = []
  private var actions: [(String, () -> Void)] = []

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Send to"
    tableView.accessibilityIdentifier = "share.chats"
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
    navigationItem.leftBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .cancel, target: self, action: #selector(cancelTapped))
    navigationItem.leftBarButtonItem?.accessibilityIdentifier = "share.cancel"
  }

  @objc private func cancelTapped() { onCancel() }

  func showLoading() {
    set(lines: ["Loading chats…"], chats: [], actions: [])
  }

  func show(message: String) {
    set(lines: [message], chats: [], actions: [])
  }

  /// `notes`: items that couldn't be read, which won't be sent.
  func show(chats: [ShareChat], notes: [String] = []) {
    let usable = chats.filter { $0.unavailable == nil }
    set(lines: (usable.isEmpty ? ["No chat can take \(summary)."] : []) + notes, chats: chats, actions: [])
  }

  func showSending(to name: String) {
    navigationItem.leftBarButtonItem?.isEnabled = false
    set(lines: ["Sending \(summary) to \(name)…"], chats: [], actions: [])
  }

  func showDone(sent: Int) {
    set(lines: ["Sent"], chats: [], actions: [])
  }

  func showResults(lines: [String], retry: (() -> Void)?, done: @escaping () -> Void) {
    navigationItem.leftBarButtonItem?.isEnabled = false
    let all = lines.isEmpty ? ["Nothing was sent."] : lines
    var actions: [(String, () -> Void)] = []
    if let retry { actions.append(("Try again", retry)) }
    actions.append(("Done", done))
    set(lines: all, chats: [], actions: actions)
  }

  private func set(lines: [String], chats: [ShareChat], actions: [(String, () -> Void)]) {
    self.lines = lines
    self.chats = chats
    self.actions = actions
    tableView.reloadData()
  }

  override func numberOfSections(in tableView: UITableView) -> Int { 3 }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    [lines.count, chats.count, actions.count][section]
  }

  override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    section == 1 && !chats.isEmpty ? summary : nil
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
    switch indexPath.section {
    case 0:
      cell.textLabel?.text = lines[indexPath.row]
      cell.textLabel?.numberOfLines = 0
      cell.selectionStyle = .none
      cell.accessibilityIdentifier = "share.message"
    case 1:
      let chat = chats[indexPath.row]
      cell.textLabel?.text = chat.name
      cell.detailTextLabel?.text = chat.unavailable
      let usable = chat.unavailable == nil
      cell.textLabel?.isEnabled = usable
      cell.detailTextLabel?.isEnabled = usable
      cell.selectionStyle = usable ? .default : .none
      cell.accessibilityIdentifier = "share.chat"
      cell.accessibilityTraits = usable ? .button : [.button, .notEnabled]
    default:
      cell.textLabel?.text = actions[indexPath.row].0
      cell.textLabel?.textColor = view.tintColor
      cell.accessibilityIdentifier = "share.action"
    }
    return cell
  }

  override func tableView(_ tableView: UITableView, willSelectRowAt indexPath: IndexPath) -> IndexPath? {
    switch indexPath.section {
    case 1: return chats[indexPath.row].unavailable == nil ? indexPath : nil
    case 2: return indexPath
    default: return nil
    }
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    if indexPath.section == 1 {
      onChoose(chats[indexPath.row])
    } else if indexPath.section == 2 {
      actions[indexPath.row].1()
    }
  }
}
