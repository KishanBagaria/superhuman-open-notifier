// Superhuman Open Notifier
//
// Watches Superhuman's local "recent opens" feed (the `activity_feed` table in each
// account's SQLite database) and posts a macOS notification whenever someone opens
// one of your emails.
//
// Usage:
//   SuperhumanOpenNotifier            run the background watcher (what launchd runs)
//   SuperhumanOpenNotifier --list     print the current opens feed for each account and exit
//   SuperhumanOpenNotifier --test     send a test notification and exit

import Cocoa
import SQLite3
import UserNotifications

// MARK: - Logging (first: globals in main.swift initialize top to bottom)

let logDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func log(_ message: String) {
    print("[\(logDateFormatter.string(from: Date()))] \(message)")
    fflush(stdout)
}

// MARK: - Configuration

let home = FileManager.default.homeDirectoryForCurrentUser.path
let superhumanFS = home + "/Library/Application Support/Superhuman/File System"
let supportDir = home + "/Library/Application Support/Superhuman Open Notifier"
let stateFile = supportDir + "/state.json"
let configFile = supportDir + "/config.json"

let settleDelay: TimeInterval = 5          // wait after a file change before reading
let maxIndividualNotifications = 5         // more opens than this at once → one summary notification
let superhumanBundleID = "com.superhuman.electron"
let msPerDay: Int64 = 86_400_000
let lateArrivalMs: Int64 = msPerDay        // allowance for opens that sync late
let stateSaveIntervalMs: Int64 = 3_600_000 // save lastCheck at least this often

/// Optional config at ~/Library/Application Support/Superhuman Open Notifier/config.json.
/// Without one (or without "accounts"), every Superhuman account on this Mac is watched.
struct Config: Decodable {
    struct Account: Decodable {
        let email: String    // the address you signed in to Superhuman with
        let label: String?   // shown in notifications; defaults to the email
    }
    var accounts: [Account]?
    var pollIntervalMinutes: Double?
}

func loadConfig() -> Config {
    guard let data = FileManager.default.contents(atPath: configFile) else { return Config() }
    do {
        return try JSONDecoder().decode(Config.self, from: data)
    } catch {
        log("Ignoring invalid config at \(configFile): \(error)")
        return Config()
    }
}

let config = loadConfig()
let pollInterval: TimeInterval = max(1, config.pollIntervalMinutes ?? 10) * 60

/// The accounts to watch (lowercased), or nil to watch all of them.
let configuredEmails: [String]? = config.accounts.map { $0.map { $0.email.lowercased() } }

func label(for email: String) -> String {
    config.accounts?.first { $0.email.lowercased() == email }?.label ?? email
}

func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

// MARK: - Superhuman's slot files

// Superhuman keeps its SQLite files in a pool of numbered "slot" files. Each slot starts
// with a 4096-byte header holding the logical file name ("/you@example.com.sqlite3",
// "/you@example.com.sqlite3-journal", or empty if unused), followed by the file's data.
// Slots are reused rather than deleted, so a database can move to another slot at any time.

let slotHeaderSize = UInt64(OFFSET_VFS_HEADER_SIZE)

struct Slot {
    let name: String      // lowercased logical name, e.g. "/you@example.com.sqlite3"
    let path: String
    let size: Int
    let modified: Date
}

func readBytes(_ path: String, at offset: UInt64, count: Int) -> Data? {
    guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    do {
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count)
    } catch {
        return nil
    }
}

/// The logical name in a slot's header, lowercased, or nil if the slot is unused.
func slotName(_ path: String) -> String? {
    guard let header = readBytes(path, at: 0, count: 512), header.first == UInt8(ascii: "/"),
          let name = String(data: header.prefix(while: { $0 != 0 }), encoding: .utf8) else { return nil }
    return name.lowercased()
}

func scanSlots() -> [Slot] {
    let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
    guard let enumerator = FileManager.default.enumerator(
        at: URL(fileURLWithPath: superhumanFS), includingPropertiesForKeys: keys) else { return [] }
    var slots: [Slot] = []
    for case let url as URL in enumerator {
        guard let values = try? url.resourceValues(forKeys: Set(keys)),
              values.isRegularFile == true, let size = values.fileSize, size >= Int(slotHeaderSize),
              let name = slotName(url.path) else { continue }
        slots.append(Slot(name: name, path: url.path, size: size,
                          modified: values.contentModificationDate ?? .distantPast))
    }
    return slots
}

let dbSuffix = ".sqlite3"
func dbName(_ email: String) -> String { "/\(email)\(dbSuffix)" }
func journalName(_ email: String) -> String { dbName(email) + "-journal" }

/// "/you@example.com.sqlite3" → "you@example.com"; nil for other files.
func accountEmail(fromSlotName name: String) -> String? {
    guard name.hasPrefix("/"), name.hasSuffix(dbSuffix), name.contains("@") else { return nil }
    return String(name.dropFirst().dropLast(dbSuffix.count))
}

/// Account email (lowercased) → database slot path, limited to the configured accounts.
/// If an account somehow has several slots, the most recently modified wins.
func findDatabases(_ slots: [Slot]) -> [String: String] {
    var best: [String: Slot] = [:]
    for slot in slots {
        guard let email = accountEmail(fromSlotName: slot.name) else { continue }
        if let configuredEmails, !configuredEmails.contains(email) { continue }
        if let existing = best[email], existing.modified >= slot.modified { continue }
        best[email] = slot
    }
    return best.mapValues(\.path)
}

/// True while a rollback journal slot holds a live journal, i.e. Superhuman is mid-write.
/// (SQLite can't see this journal itself, because it isn't at "<slot path>-journal".)
func journalActive(_ path: String) -> Bool {
    readBytes(path, at: slotHeaderSize, count: 8) == Data([0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7])
}

/// Changes whenever Superhuman writes to the file.
func writeStamp(_ path: String) -> String? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let modified = attrs[.modificationDate] as? Date else { return nil }
    return "\(modified.timeIntervalSince1970):\(attrs[.size] ?? 0)"
}

// MARK: - Reading the database

struct ReadError: Error, CustomStringConvertible {
    let description: String
}

final class Database {
    private var handle: OpaquePointer?

    init(path: String) throws {
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, OFFSET_VFS_NAME)
        guard rc == SQLITE_OK else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            sqlite3_close(handle)
            throw ReadError(description: "open failed: \(msg)")
        }
    }

    deinit { sqlite3_close(handle) }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw ReadError(description: String(cString: sqlite3_errmsg(handle)))
        }
    }

    func query(_ sql: String, _ params: [String] = [], row: (OpaquePointer) -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ReadError(description: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, p) in params.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), p, -1, transient)
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { row(stmt!); continue }
            if rc == SQLITE_DONE { return }
            throw ReadError(description: String(cString: sqlite3_errmsg(handle)))
        }
    }
}

func text(_ stmt: OpaquePointer, _ col: Int32) -> String? {
    sqlite3_column_text(stmt, col).map { String(cString: $0) }
}

struct FeedRow {
    let threadId: String
    let messageId: String
    let email: String
    let updatedAt: Int64   // ms since epoch
    var key: String { "\(threadId)|\(email.lowercased())" }
}

struct OpenEvent {
    let row: FeedRow
    let name: String
    let subject: String
}

func readFeed(_ db: Database) throws -> [FeedRow] {
    var rows: [FeedRow] = []
    try db.query("SELECT thread_id, message_id, email, updated_at FROM activity_feed WHERE email IS NOT NULL ORDER BY updated_at") { s in
        rows.append(FeedRow(threadId: text(s, 0) ?? "", messageId: text(s, 1) ?? "",
                            email: text(s, 2) ?? "", updatedAt: sqlite3_column_int64(s, 3)))
    }
    return rows
}

/// Fills in the opener's name and the email's subject. Best effort: if a lookup fails
/// (say, Superhuman changed its schema), falls back to the email address and "(no subject)".
func describe(_ row: FeedRow, _ db: Database) -> OpenEvent {
    let email = row.email.lowercased()
    var name: String?
    var subject: String?

    var threadJSON: String?
    try? db.query("SELECT json FROM threads WHERE thread_id = ?", [row.threadId]) { threadJSON = text($0, 0) }
    if let json = threadJSON?.data(using: .utf8),
       let thread = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
       let messages = thread["messages"] as? [[String: Any]] {
        let message = messages.first { $0["id"] as? String == row.messageId } ?? messages.last
        subject = message?["subject"] as? String

        // The name the person uses on this thread, e.g. "Jane Doe <jane@example.com>".
        search: for m in messages.reversed() {
            for field in ["from", "to", "cc", "bcc", "replyTo"] {
                let people: [[String: Any]]
                if let one = m[field] as? [String: Any] { people = [one] }
                else { people = m[field] as? [[String: Any]] ?? [] }
                for p in people where (p["email"] as? String)?.lowercased() == email {
                    if let n = p["name"] as? String, !n.isEmpty, n.lowercased() != email {
                        name = n
                        break search
                    }
                }
            }
        }
    }

    if name == nil {
        try? db.query("""
            SELECT name FROM contacts WHERE email = ? COLLATE NOCASE AND name IS NOT NULL AND name <> ''
            ORDER BY score DESC LIMIT 1
            """, [row.email]) { name = text($0, 0) }
    }

    let trimmedSubject = subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    // Superhuman records "unknown" when it can't tell who opened the email (e.g. it was forwarded).
    return OpenEvent(row: row, name: name ?? (email == "unknown" ? "Someone" : row.email),
                     subject: trimmedSubject.isEmpty ? "(no subject)" : trimmedSubject)
}

/// Finds the account's database and runs `body` against a read-only connection, returning
/// the result and the slot the database was in. Superhuman doesn't lock these files, so a
/// read can see a half-written database without SQLite noticing; we skip reads while its
/// journal is live, retry if the file changed during the read, and re-check the slot's
/// name afterwards in case the slot was reused.
/// Blocks while retrying: call off the main thread.
func consistentRead<T>(_ email: String, _ body: (Database) throws -> T) throws -> (result: T, path: String) {
    var lastError: Error = ReadError(description: "Superhuman kept writing; will try again")
    for attempt in 1...5 {
        if attempt > 1 { Thread.sleep(forTimeInterval: 2) }
        let slots = scanSlots()
        guard let path = findDatabases(slots)[email] else {
            throw ReadError(description: "database not found (is the account signed in to Superhuman?)")
        }
        let journal = slots.first { $0.name == journalName(email) }?.path
        let writing = { journal.map(journalActive) ?? false }
        guard !writing(), let before = writeStamp(path) else { continue }
        do {
            let db = try Database(path: path)
            try db.exec("BEGIN")
            let result = try body(db)
            try? db.exec("COMMIT")
            if writeStamp(path) == before, !writing(), slotName(path) == dbName(email) {
                return (result, path)
            }
        } catch {
            lastError = error
        }
    }
    throw lastError
}

// MARK: - State (what we've already seen)

struct AccountState: Codable, Equatable {
    var seen: [String: Int64] = [:]   // "thread|opener" → updated_at of the last open we know about
    var lastCheck: Int64 = 0          // when we last read this account successfully (ms)
}

func loadState() -> [String: AccountState] {
    guard let data = FileManager.default.contents(atPath: stateFile) else { return [:] }
    if let state = try? JSONDecoder().decode([String: AccountState].self, from: data) { return state }
    log("Couldn't read \(stateFile); starting fresh")
    return [:]
}

func saveState(_ state: [String: AccountState]) {
    do {
        try FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(state)
        try data.write(to: URL(fileURLWithPath: stateFile), options: .atomic)
    } catch {
        log("Couldn't save state: \(error)")
    }
}

// MARK: - Notifications

/// "opened 3 hours ago" when the open happened well before we noticed it (late sync,
/// backup poll, Mac asleep); nil otherwise. The text is fixed once posted, and macOS
/// already shows when each notification arrived, so a fresh open needs no time.
func lateOpenTime(_ ms: Int64) -> String? {
    let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    if Date().timeIntervalSince(date) < 5 * 60 { return nil }
    let f = RelativeDateTimeFormatter()
    f.unitsStyle = .full
    return "opened " + f.localizedString(for: date, relativeTo: Date())
}

func post(_ id: String, title: String, subtitle: String, body: String) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.subtitle = subtitle
    content.body = body
    content.sound = .default
    content.threadIdentifier = "superhuman-opens"
    let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request) { error in
        if let error { log("Notification failed: \(error.localizedDescription)") }
    }
}

func notify(_ events: [OpenEvent], account: String) {
    let label = label(for: account)
    if events.count > maxIndividualNotifications {
        var names: [String] = []
        for e in events where !names.contains(e.name) { names.append(e.name) }
        post("summary-\(account)-\(nowMs())",
             title: "\(events.count) new opens",
             subtitle: label,
             body: names.joined(separator: ", "))
        return
    }
    for e in events {
        post("\(account)|\(e.row.key)|\(e.row.updatedAt)",
             title: "\(e.name) opened your email",
             subtitle: e.subject,
             body: [label, lateOpenTime(e.row.updatedAt)].compactMap { $0 }.joined(separator: " · "))
    }
}

/// A made-up open, posted through `notify` so `--test` shows exactly what a real one looks like.
func testEvent() -> OpenEvent {
    OpenEvent(row: FeedRow(threadId: "test-\(nowMs())", messageId: "", email: "jane@example.com", updatedAt: nowMs()),
              name: "Jane Doe", subject: "Re: Quick question")
}

// MARK: - Watcher

/// All state lives on one serial background queue, so reads (and their retries) never
/// block the main thread.
final class Watcher {
    private let queue = DispatchQueue(label: "superhuman-open-notifier.watcher")
    private var watched: [String: (path: String, source: DispatchSourceFileSystemObject)] = [:]
    private var missing: Set<String> = []
    private var lastStamp: [String: String] = [:]   // file stamp at the last successful read
    private var lastSaved: Int64 = 0
    private var checkScheduled = false
    private var state = loadState()
    private var pollTimer: DispatchSourceTimer?

    func start() {
        queue.async { [self] in
            refreshWatches()
            check(reason: "startup")
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
            timer.setEventHandler { [weak self] in
                self?.refreshWatches()
                self?.check(reason: "poll")
            }
            timer.resume()
            pollTimer = timer
        }
    }

    /// Watches each account's current database slot, picking up new accounts and moved slots.
    private func refreshWatches() {
        let found = findDatabases(scanSlots())
        for account in configuredEmails ?? found.keys.sorted() {
            if let path = found[account] {
                missing.remove(account)
                watch(account, path)
            } else if missing.insert(account).inserted {
                log("\(account): database not found (is the account signed in to Superhuman?)")
            }
        }
    }

    private func watch(_ account: String, _ path: String) {
        if watched[account]?.path == path { return }
        watched.removeValue(forKey: account)?.source.cancel()
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { log("Couldn't watch \(path)"); return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke], queue: queue)
        source.setEventHandler { [weak self] in self?.scheduleCheck() }
        source.setCancelHandler { close(fd) }
        source.resume()
        watched[account] = (path, source)
        log("\(account): using \(path)")
    }

    /// Superhuman writes often, so coalesce: at most one check per `settleDelay`.
    private func scheduleCheck() {
        guard !checkScheduled else { return }
        checkScheduled = true
        queue.asyncAfter(deadline: .now() + settleDelay) { [weak self] in
            guard let self else { return }
            checkScheduled = false
            check(reason: "change")
        }
    }

    /// Reads every account whose database file changed since its last successful read.
    private func check(reason: String) {
        for (account, current) in watched.sorted(by: { $0.key < $1.key }) {
            if let stamp = writeStamp(current.path), stamp == lastStamp[account] { continue }

            let previous = state[account]
            let now = nowMs()
            do {
                let ((rows, events), path) = try consistentRead(account) { db -> ([FeedRow], [OpenEvent]) in
                    // Ignore timestamps from the future: they'd only be a bad read.
                    let rows = try readFeed(db).filter { $0.updatedAt <= now + 3_600_000 }
                    guard let previous else { return (rows, []) }   // first run: record silently
                    // New, or re-opened since we last saw it. Rows older than our last check
                    // (less an allowance for late syncs) are history resurfacing, not news.
                    let fresh = rows.filter { row in
                        row.updatedAt > (previous.seen[row.key] ?? -1)
                            && row.updatedAt >= previous.lastCheck - lateArrivalMs
                    }
                    return (rows, fresh.map { describe($0, db) })
                }
                watch(account, path)   // no-op unless the database moved to another slot
                lastStamp[account] = writeStamp(path)

                // Only opens inside the late-arrival window can still matter for re-open checks.
                var updated = previous ?? AccountState()
                for row in rows { updated.seen[row.key] = max(updated.seen[row.key] ?? 0, row.updatedAt) }
                updated.seen = updated.seen.filter { $0.value >= now - 2 * lateArrivalMs }
                updated.lastCheck = now
                state[account] = updated
                if updated.seen != previous?.seen || now - lastSaved >= stateSaveIntervalMs {
                    saveState(state)
                    lastSaved = now
                }

                if previous == nil {
                    log("\(account): first run, recorded \(rows.count) existing opens without notifying")
                }
                for e in events {
                    log("\(account): \(e.name) <\(e.row.email)> opened \"\(e.subject)\" (\(reason))")
                }
                if !events.isEmpty { notify(events, account: account) }
            } catch {
                log("\(account): read failed (\(reason)): \(error)")
            }
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let watcher = Watcher()
    let testMode: Bool

    init(testMode: Bool) { self.testMode = testMode }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            DispatchQueue.main.async {
                if !granted {
                    log("Notifications are not allowed. Enable them in System Settings → Notifications → Superhuman Open Notifier. \(error?.localizedDescription ?? "")")
                }
                if self.testMode {
                    notify([testEvent()], account: configuredEmails?.first ?? "you@example.com")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { NSApp.terminate(nil) }
                }
            }
        }
        if !testMode {
            log("Started. Watching \(configuredEmails?.joined(separator: ", ") ?? "all Superhuman accounts")")
            watcher.start()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: superhumanBundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        completionHandler()
    }
}

// MARK: - Entry point

guard offset_vfs_register() == SQLITE_OK else {
    log("Couldn't register the SQLite VFS")
    exit(1)
}

let args = CommandLine.arguments.dropFirst()

if args.contains("--list") {
    let found = findDatabases(scanSlots())
    for account in configuredEmails ?? found.keys.sorted() {
        print("== \(account) (\(label(for: account)))")
        guard let path = found[account] else { print("   database not found"); continue }
        print("   \(path)")
        do {
            let (events, _) = try consistentRead(account) { db in try readFeed(db).reversed().map { describe($0, db) } }
            for e in events {
                let when = logDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(e.row.updatedAt) / 1000))
                print("   \(when)  \(e.name) <\(e.row.email)>  \(e.subject)")
            }
        } catch {
            print("   read failed: \(error)")
        }
    }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate(testMode: args.contains("--test"))
app.delegate = delegate
app.run()
