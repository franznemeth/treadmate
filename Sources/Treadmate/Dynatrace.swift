import Foundation
import Observation
import PadCore
import Security

/// Sessions are written to disk first and deleted only after Dynatrace accepted them,
/// so nothing is lost when offline or misconfigured. The folder is the queue.
/// New sessions wait `review` seconds before upload so they can be discarded.
@Observable
final class Outbox {
  struct Pending: Identifiable {
    let file: URL
    let session: Session
    let saved: Date
    var id: URL { file }
  }

  static let review: Duration = .seconds(120)  // ponytail: fixed; make it a setting if 2 min is wrong
  private(set) var pending: [Pending] = []
  private(set) var status = ""
  private(set) var last: Session?
  var tokenDraft = Keychain.token ?? ""

  @ObservationIgnored private let dir = URL.applicationSupportDirectory.appending(path: "WalkingPad/outbox")  // path kept from the old name
  @ObservationIgnored private var flushing = false

  init() { refresh() }

  func add(_ s: Session) {
    last = s
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try JSONEncoder().encode(s).write(to: dir.appending(path: "\(Int(s.start.timeIntervalSince1970)).json"))
    } catch {
      status = "Could not save session: \(error.localizedDescription)"
    }
    refresh()
    Task {
      try? await Task.sleep(for: Self.review)
      await flush()
    }
  }

  func discard(_ p: Pending) {
    try? FileManager.default.removeItem(at: p.file)
    status = "Discarded session from \(p.session.start.formatted(date: .abbreviated, time: .shortened))"
    refresh()
  }

  /// Uploads sessions older than the review window; `force` sends all of them now.
  func flush(force: Bool = false) async {
    guard !flushing else { return }
    flushing = true
    defer {
      flushing = false
      refresh()
    }
    refresh()
    let cutoff = Date.now.addingTimeInterval(-TimeInterval(Self.review.components.seconds))
    let due = pending.filter { force || $0.saved <= cutoff }
    guard !due.isEmpty else { return }
    let tenant = UserDefaults.standard.string(forKey: "tenant") ?? ""
    guard !tenant.isEmpty, let token = Keychain.token else {
      status = "Set Dynatrace tenant and token in Settings (⌘,)"
      return
    }
    for p in due {
      let s = p.session
      do {
        guard FileManager.default.fileExists(atPath: p.file.path) else { continue }  // discarded meanwhile
        try await send(s, tenant: tenant, token: token)
        try FileManager.default.removeItem(at: p.file)
        status = "Sent session from \(s.start.formatted(date: .abbreviated, time: .shortened))"
      } catch {
        status = "Upload failed: \(error.localizedDescription)"
        return
      }
    }
  }

  func saveToken() {
    status = Keychain.save(tokenDraft) ? "Token saved to Keychain" : "Keychain error"
    Task { await flush() }
  }

  private func refresh() {
    let files = (try? FileManager.default.contentsOfDirectory(
      at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    pending = files.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }.compactMap { file in
      guard let s = try? JSONDecoder().decode(Session.self, from: Data(contentsOf: file)) else { return nil }
      let saved = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
      return Pending(file: file, session: s, saved: saved)
    }
  }

  private func send(_ s: Session, tenant: String, token: String) async throws {
    // the web UI lives on {env}.apps.…; the ingest API only answers on {env}.…
    let url = tenant.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ".apps.", with: ".")
    guard let base = URL(string: url), base.scheme == "https" else {
      throw Failure(message: "Tenant URL must start with https://")
    }
    var req = URLRequest(url: base.appending(path: "api/v2/bizevents/ingest"))
    req.httpMethod = "POST"
    // platform tokens (dt0s16.) are Bearer, classic access tokens (dt0c01.) are Api-Token
    req.setValue("\(token.hasPrefix("dt0s16.") ? "Bearer" : "Api-Token") \(token)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try JSONSerialization.data(withJSONObject: s.bizevent)
    let (data, resp) = try await URLSession.shared.data(for: req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(code) else {
      throw Failure(message: "HTTP \(code) \(String(decoding: data.prefix(200), as: UTF8.self))")
    }
  }

  struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }
}

enum Keychain {
  private static let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "walkingpad.dynatrace",  // id kept from the old name
  ]

  static var token: String? {
    var q = query
    q[kSecReturnData as String] = true
    var out: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
    return String(decoding: d, as: UTF8.self)
  }

  static func save(_ token: String) -> Bool {
    SecItemDelete(query as CFDictionary)
    guard !token.isEmpty else { return true }
    var q = query
    q[kSecValueData as String] = Data(token.utf8)
    return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
  }
}
