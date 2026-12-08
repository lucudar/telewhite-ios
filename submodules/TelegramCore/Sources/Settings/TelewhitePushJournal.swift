import Foundation
import Darwin

// Telewhite: «Журнал уведомлений» — a small always-on text log of everything push delivery
// depends on, exported from Telewhite Mods → Developer.
//
// Why it exists. On a sideloaded build installed over another client (to inherit its session,
// see docs/telewhite.md, «Пуши через унаследованную сессию»), pushes hinge on things no screen
// shows: which data container the app opened and whether it found the old accounts there, what
// the signing profile grants (aps-environment, app groups), whether the server accepted the
// device token for each account and under which app's session, and whether the Notification
// Service extension ran and managed to decrypt. Telegram's own logs are off by default, so a
// failure on the owner's phone used to leave nothing to look at.
//
// Privacy. Only states, error codes, counts and the last digits of identifiers are written:
// no message text, names, phone numbers, full tokens or full ids. The file is meant to be sent
// to whoever is debugging.
//
// Placement. TelegramCore, Foundation only, because every writer links it: the app, the
// Notification Service extension and the token registration in this module. The file lives in
// the shared data root (the app group container), so the app and the extension write one
// journal. Each line is a single write(2) on an O_APPEND descriptor, which keeps lines from the
// two processes whole. Size is capped: past `maxSize` the oldest half is dropped.
public enum TelewhitePushJournal {
    public static let fileName = "telewhite-push-journal.log"

    private static let maxSize: Int = 256 * 1024
    private static let keepSize: Int = 128 * 1024

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var directoryPath: String?
        // Lines logged before `configure` — kept so the first launch lines are not lost.
        var pending: [String] = []
        let formatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS xxx"
            return formatter
        }()
        let dayFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter
        }()
    }

    private static let state = State()

    /// Points the journal at a directory both the app and the extension can reach.
    public static func configure(directory: String) {
        let state = self.state
        state.lock.lock()
        defer { state.lock.unlock() }
        let _ = try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: nil)
        state.directoryPath = directory
        let lines = state.pending
        state.pending.removeAll()
        for line in lines {
            self.appendLocked(line, directory: directory)
        }
    }

    public static var filePath: String? {
        let state = self.state
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.directoryPath.flatMap { $0 + "/" + self.fileName }
    }

    /// `source` says who wrote the line: "app", "nse" (Notification Service) or "core".
    public static func log(_ source: String, _ message: String) {
        let state = self.state
        state.lock.lock()
        defer { state.lock.unlock() }
        let line = "\(state.formatter.string(from: Date())) [\(source)] \(message)\n"
        guard let directory = state.directoryPath else {
            if state.pending.count < 100 {
                state.pending.append(line)
            }
            return
        }
        self.appendLocked(line, directory: directory)
    }

    public static func readAll() -> String {
        guard let path = self.filePath, let data = FileManager.default.contents(atPath: path) else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    public static func fileSize() -> Int {
        guard let path = self.filePath, let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return 0
        }
        return (attributes[.size] as? NSNumber)?.intValue ?? 0
    }

    public static func clear() {
        let state = self.state
        state.lock.lock()
        defer { state.lock.unlock() }
        guard let directory = state.directoryPath else {
            return
        }
        let _ = try? FileManager.default.removeItem(atPath: directory + "/" + self.fileName)
    }

    private static func appendLocked(_ line: String, directory: String) {
        let path = directory + "/" + self.fileName
        let fd = Darwin.open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        if fd < 0 {
            return
        }
        let data = Data(line.utf8)
        data.withUnsafeBytes { buffer in
            if let baseAddress = buffer.baseAddress {
                let _ = Darwin.write(fd, baseAddress, buffer.count)
            }
        }
        let size = Darwin.lseek(fd, 0, SEEK_END)
        Darwin.close(fd)
        if size > off_t(self.maxSize) {
            self.trimLocked(path: path)
        }
    }

    private static func trimLocked(path: String) {
        guard let data = FileManager.default.contents(atPath: path), data.count > self.keepSize else {
            return
        }
        var tail = data.suffix(self.keepSize)
        if let newline = tail.firstIndex(of: 0x0A) {
            tail = tail[tail.index(after: newline)...]
        }
        var result = Data("… начало журнала обрезано по размеру\n".utf8)
        result.append(tail)
        let _ = try? result.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    // MARK: - Helpers for the writers

    /// The last four digits only: enough to tell accounts apart in one journal.
    public static func maskedId(_ value: Int64) -> String {
        let text = String(value)
        if text.count <= 4 {
            return text
        }
        return "…\(text.suffix(4))"
    }

    public static func tokenTail(_ token: Data) -> String {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        return "…\(hex.suffix(6)) (\(token.count) байт)"
    }

    /// The shape of a push payload without its content: which keys came, whether the encrypted
    /// part is there, and the delivery flags iOS acts on.
    public static func describePayload(_ payload: [AnyHashable: Any]) -> String {
        let keys = payload.keys.map { "\($0)" }.sorted()
        var parts: [String] = ["ключи: \(keys.joined(separator: ","))"]
        parts.append("зашифрованная часть p: \(payload["p"] is String ? "есть" : "нет")")
        if let aps = payload["aps"] as? [AnyHashable: Any] {
            var flags: [String] = []
            if aps["alert"] != nil {
                flags.append("alert")
            }
            if let alert = aps["alert"] as? [AnyHashable: Any], let locKey = alert["loc-key"] as? String {
                flags.append("loc-key=\(locKey)")
            }
            if let value = aps["mutable-content"] as? NSNumber, value.intValue == 1 {
                flags.append("mutable-content")
            }
            if let value = aps["content-available"] as? NSNumber, value.intValue == 1 {
                flags.append("content-available")
            }
            if aps["sound"] != nil {
                flags.append("sound")
            }
            if aps["badge"] != nil {
                flags.append("badge")
            }
            parts.append("aps: \(flags.isEmpty ? "пусто" : flags.joined(separator: ","))")
        } else {
            parts.append("aps: нет")
        }
        return parts.joined(separator: "; ")
    }

    /// What the signing profile embedded in `bundle` grants. Push delivery to a sideloaded build
    /// needs `aps-environment`; sharing data with the extension needs an app group.
    public static func signingProfileSummary(bundle: Bundle = .main) -> String {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"), let data = try? Data(contentsOf: url) else {
            return "embedded.mobileprovision нет"
        }
        guard let start = data.range(of: Data("<?xml".utf8)), let end = data.range(of: Data("</plist>".utf8), options: [], in: start.lowerBound ..< data.endIndex) else {
            return "профиль не читается"
        }
        let plistData = data.subdata(in: start.lowerBound ..< end.upperBound)
        guard let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] else {
            return "профиль не читается"
        }
        var parts: [String] = []
        if let name = plist["Name"] as? String {
            parts.append("профиль «\(name)»")
        }
        if let team = plist["TeamName"] as? String {
            parts.append("команда «\(team)»")
        }
        let entitlements = plist["Entitlements"] as? [String: Any] ?? [:]
        if let appId = entitlements["application-identifier"] as? String {
            parts.append("App ID \(appId)")
        }
        parts.append("aps-environment: \((entitlements["aps-environment"] as? String) ?? "нет")")
        let groups = entitlements["com.apple.security.application-groups"] as? [String] ?? []
        parts.append("app groups: \(groups.isEmpty ? "нет" : groups.joined(separator: ","))")
        if let expiration = plist["ExpirationDate"] as? Date {
            parts.append("действует до \(self.state.dayFormatter.string(from: expiration))")
        }
        if let allDevices = plist["ProvisionsAllDevices"] as? Bool, allDevices {
            parts.append("enterprise (все устройства)")
        } else if let devices = plist["ProvisionedDevices"] as? [String] {
            parts.append("устройств в профиле: \(devices.count)")
        }
        return parts.joined(separator: "; ")
    }

    /// What a data root holds. `basePath` is the container that has `telegram-data` inside.
    public static func describeDataRoot(_ basePath: String) -> String {
        let fileManager = FileManager.default
        let rootPath = basePath + "/telegram-data"
        guard fileManager.fileExists(atPath: rootPath) else {
            return "telegram-data нет — данных другого клиента здесь нет"
        }
        let hasMetadata = fileManager.fileExists(atPath: rootPath + "/accounts-metadata")
        let accountFolders = ((try? fileManager.contentsOfDirectory(atPath: rootPath)) ?? []).filter { $0.hasPrefix("account-") }
        let hasKey = fileManager.fileExists(atPath: rootPath + "/.tempkey")
        return "accounts-metadata: \(hasMetadata ? "есть" : "нет"); папок аккаунтов: \(accountFolders.count); ключ базы .tempkey: \(hasKey ? "есть" : "нет")"
    }

    /// Extensions packed into the app: without NotificationService a push cannot be decrypted
    /// and iOS shows the server's placeholder text.
    public static func bundledExtensions(bundle: Bundle = .main) -> String {
        guard let url = bundle.builtInPlugInsURL, let items = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            return "нет"
        }
        let names = items.filter { $0.hasSuffix(".appex") }.map { String($0.dropLast(6)) }.sorted()
        return names.isEmpty ? "нет" : names.joined(separator: ",")
    }

    /// The first lines of every app launch. Call before `telegram-data` is created, so a fresh
    /// install reads as one.
    public static func logLaunch(appGroupName: String, groupContainerPath: String?, dataBasePath: String?, apiId: Int32) {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "?"
        let build = (info?["CFBundleVersion"] as? String) ?? "?"
        let bundleId = Bundle.main.bundleIdentifier ?? "?"
        self.log("app", "──── Запуск Telewhite \(version) (\(build)), bundle id \(bundleId), api_id сборки \(apiId), iOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        self.log("app", "Подпись: \(self.signingProfileSummary())")
        self.log("app", "Расширения в сборке: \(self.bundledExtensions())")
        if groupContainerPath != nil {
            self.log("app", "Группа \(appGroupName): доступна")
        } else {
            self.log("app", "Группа \(appGroupName): НЕдоступна — расширение уведомлений не увидит данные приложения")
        }
        if let dataBasePath = dataBasePath {
            let kind = dataBasePath == groupContainerPath ? "контейнер группы" : "личная папка приложения (запасной путь sideload)"
            self.log("app", "Данные: \(kind); \(self.describeDataRoot(dataBasePath))")
        } else {
            self.log("app", "Данные: контейнер не найден, приложение не сможет открыть базу")
        }
    }
}
