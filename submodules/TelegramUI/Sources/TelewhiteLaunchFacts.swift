import Foundation
import TelegramCore
import BuildConfig

// Telewhite: what the launch report says (the screen and the watch that shows it are in
// TelewhiteLaunchReport.swift).
//
// Foundation only and read-only: nothing in the data folders is created, moved or deleted. That
// also lets the whole file be compiled and run outside the app, against a fake container.

enum TelewhiteLaunchFailure {
    case missingContainer
    case windowNotShown
    case stuck
    case requested

    var journalName: String {
        switch self {
        case .missingContainer:
            return "нет общей папки"
        case .windowNotShown:
            return "окно не показано"
        case .stuck:
            return "запуск завис"
        case .requested:
            return "по запросу"
        }
    }

    var title: String {
        switch self {
        case .missingContainer, .windowNotShown, .stuck:
            return "Telewhite не запустился"
        case .requested:
            return "Отчёт о запуске Telewhite"
        }
    }
}

// Mirrors how AppDelegate chooses `maybeAppGroupUrl`.
func telewhiteLaunchDataContainerIsMissing() -> Bool {
    #if TELEGRAM_SIDELOAD
    // The build without extensions falls back to Application Support, so it always has a place.
    return false
    #else
    guard let bundleId = Bundle.main.bundleIdentifier else {
        return true
    }
    let appGroupName = BuildConfig.telewhiteResolvedAppGroupName(bundleId) ?? "group.\(bundleId)"
    return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName) == nil
    #endif
}

// What the embedded provisioning profile allows. The file is a CMS envelope around a plist;
// iOS has no CMS API, so the plist is cut out by its tags.
private func telewhiteLaunchProfileEntitlements() -> [String: Any]? {
    guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"), let data = try? Data(contentsOf: url) else {
        return nil
    }
    guard let start = data.range(of: Data("<?xml".utf8)), let end = data.range(of: Data("</plist>".utf8), options: [], in: start.lowerBound ..< data.endIndex) else {
        return nil
    }
    let plistData = data.subdata(in: start.lowerBound ..< end.upperBound)
    guard let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] else {
        return nil
    }
    return plist["Entitlements"] as? [String: Any]
}

// What the kernel holds for this process: the entitlements of the code signature itself, which
// is what iOS enforces. The profile only says what the signature was allowed to claim, and a
// re-signing tool may drop or replace that file.
private func telewhiteLaunchSignatureEntitlements() -> [String: Any]? {
    typealias CsopsFunction = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
    // RTLD_DEFAULT
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops") else {
        return nil
    }
    let csops = unsafeBitCast(symbol, to: CsopsFunction.self)
    let capacity = 256 * 1024
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 8)
    defer {
        buffer.deallocate()
    }
    // CS_OPS_ENTITLEMENTS_BLOB: a big-endian magic and length, then the plist.
    if csops(getpid(), 7, buffer, capacity) != 0 {
        return nil
    }
    let header = buffer.assumingMemoryBound(to: UInt8.self)
    let length = (Int(header[4]) << 24) | (Int(header[5]) << 16) | (Int(header[6]) << 8) | Int(header[7])
    if length <= 8 || length > capacity {
        return nil
    }
    let data = Data(bytes: buffer.advanced(by: 8), count: length - 8)
    return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
}

private func telewhiteLaunchStrings(_ value: Any?) -> [String] {
    if let list = value as? [String] {
        return list
    }
    if let single = value as? String {
        return [single]
    }
    return []
}

// Folders that hold a `telegram-data` directory, found by a bounded walk of the app's own
// container. A client that could not get an app group keeps its data somewhere in here.
private func telewhiteLaunchDataRoots(home: String) -> [String] {
    let fileManager = FileManager.default
    var result: [String] = []
    var queue: [(path: String, depth: Int)] = [(path: home, depth: 0)]
    var index = 0
    while index < queue.count && index < 800 {
        let entry = queue[index]
        index += 1
        guard let items = try? fileManager.contentsOfDirectory(atPath: entry.path) else {
            continue
        }
        for item in items {
            let itemPath = entry.path + "/" + item
            var isDirectory: ObjCBool = false
            if !fileManager.fileExists(atPath: itemPath, isDirectory: &isDirectory) || !isDirectory.boolValue {
                continue
            }
            if item == "telegram-data" {
                result.append(entry.path)
            } else if entry.depth < 4 {
                queue.append((path: itemPath, depth: entry.depth + 1))
            }
        }
    }
    return result.sorted()
}

private func telewhiteLaunchListing(_ path: String, limit: Int) -> String {
    guard let items = try? FileManager.default.contentsOfDirectory(atPath: path) else {
        return "нет"
    }
    if items.isEmpty {
        return "пусто"
    }
    let sorted = items.sorted().map(telewhiteLaunchMaskedName)
    let shown = sorted.prefix(limit).joined(separator: ", ")
    if sorted.count > limit {
        return shown + " … всего \(sorted.count)"
    }
    return shown
}

// Account folders carry a long local id; only its end is kept, as in the journal.
private func telewhiteLaunchMaskedName(_ name: String) -> String {
    let prefix = "account-"
    if name.hasPrefix(prefix) && name.count > prefix.count + 4 {
        return prefix + "…" + String(name.suffix(4))
    }
    return name
}

private func telewhiteLaunchSize(_ bytes: Int64) -> String {
    if bytes >= 1024 * 1024 * 1024 {
        return String(format: "%.1f ГБ", Double(bytes) / (1024.0 * 1024.0 * 1024.0))
    }
    if bytes >= 1024 * 1024 {
        return String(format: "%.1f МБ", Double(bytes) / (1024.0 * 1024.0))
    }
    return "\(bytes / 1024) КБ"
}

// "The device does not have sufficient free space" is the other alert a launch can lose.
private func telewhiteLaunchFreeSpace(_ path: String) -> String {
    guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path), let free = attributes[.systemFreeSize] as? NSNumber else {
        return "?"
    }
    return telewhiteLaunchSize(free.int64Value)
}

// The database files of every account folder: their size tells an old or a foreign database
// from a fresh one.
private func telewhiteLaunchAccountLines(rootPath: String) -> [String] {
    let fileManager = FileManager.default
    guard let items = try? fileManager.contentsOfDirectory(atPath: rootPath) else {
        return []
    }
    var result: [String] = []
    for item in items.sorted() where item.hasPrefix("account-") {
        if result.count >= 6 {
            result.append("… остальные папки аккаунтов не показаны")
            break
        }
        let databasePath = rootPath + "/" + item + "/postbox/db"
        var files: [String] = []
        if let names = try? fileManager.contentsOfDirectory(atPath: databasePath) {
            for name in names.sorted() {
                let size = ((try? fileManager.attributesOfItem(atPath: databasePath + "/" + name))?[.size] as? NSNumber)?.int64Value ?? 0
                files.append("\(name) \(telewhiteLaunchSize(size))")
            }
        }
        if files.isEmpty {
            result.append("\(telewhiteLaunchMaskedName(item)): базы postbox/db нет; внутри: \(telewhiteLaunchListing(rootPath + "/" + item, limit: 8))")
        } else {
            result.append("\(telewhiteLaunchMaskedName(item)): \(files.joined(separator: ", "))")
        }
    }
    return result
}

private func telewhiteLaunchRelativePath(_ path: String, home: String) -> String {
    if path == home {
        return "(корень)"
    }
    if path.hasPrefix(home + "/") {
        return String(path.dropFirst(home.count + 1))
    }
    return path
}

private func telewhiteLaunchTail(_ text: String, lines: Int, lineLimit: Int) -> [String] {
    var result: [String] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: true).suffix(lines) {
        if line.count > lineLimit {
            result.append(String(line.prefix(lineLimit)) + "…")
        } else {
            result.append(String(line))
        }
    }
    return result
}

// Telegram's own log: the newest file with this prefix in telegram-data/logs/app-logs, its
// first and its last lines. "log-" is the full log (on by default in these builds),
// "critlog-" holds only the lines the app marked critical.
private func telewhiteLaunchTelegramLog(dataBasePath: String, prefix: String, headLines: Int, tailLines: Int) -> [String] {
    let fileManager = FileManager.default
    let logsPath = dataBasePath + "/telegram-data/logs/app-logs"
    guard let names = try? fileManager.contentsOfDirectory(atPath: logsPath) else {
        return []
    }
    let candidates = names.filter { $0.hasPrefix(prefix) }
    var newestName: String?
    var newestDate = Date.distantPast
    for name in candidates {
        guard let attributes = try? fileManager.attributesOfItem(atPath: logsPath + "/" + name), let date = attributes[.modificationDate] as? Date else {
            continue
        }
        if newestName == nil || date > newestDate {
            newestName = name
            newestDate = date
        }
    }
    guard let name = newestName, let data = try? Data(contentsOf: URL(fileURLWithPath: logsPath + "/" + name), options: .mappedIfSafe) else {
        return []
    }
    var result: [String] = ["Файл \(name), \(telewhiteLaunchSize(Int64(data.count))), таких файлов: \(candidates.count)"]
    let headBytes = 16 * 1024
    let tailBytes = 24 * 1024
    if data.count <= headBytes + tailBytes {
        let lines = telewhiteLaunchTail(String(decoding: data, as: UTF8.self), lines: Int.max, lineLimit: 240)
        if lines.count <= headLines + tailLines {
            result.append(contentsOf: lines)
        } else {
            result.append(contentsOf: lines.prefix(headLines))
            result.append("… пропущено строк: \(lines.count - headLines - tailLines)")
            result.append(contentsOf: lines.suffix(tailLines))
        }
    } else {
        let head = telewhiteLaunchTail(String(decoding: data.prefix(headBytes), as: UTF8.self), lines: Int.max, lineLimit: 240)
        result.append(contentsOf: head.prefix(headLines))
        result.append("… середина пропущена")
        result.append(contentsOf: telewhiteLaunchTail(String(decoding: data.suffix(tailBytes), as: UTF8.self), lines: tailLines, lineLimit: 240))
    }
    return result
}

// The 13.5 core shows its window from a scene delegate named in Info.plist. If a re-signing
// tool or a merge loses that entry, nothing ever makes the window visible.
private func telewhiteLaunchSceneManifestSummary() -> String {
    guard let manifest = Bundle.main.infoDictionary?["UIApplicationSceneManifest"] as? [String: Any] else {
        return "нет"
    }
    let configurations = manifest["UISceneConfigurations"] as? [String: Any]
    let roleConfigurations = configurations?["UIWindowSceneSessionRoleApplication"] as? [[String: Any]]
    guard let className = roleConfigurations?.first?["UISceneDelegateClassName"] as? String else {
        return "есть, класс делегата не указан"
    }
    return "есть, делегат \(className) (\(NSClassFromString(className) != nil ? "класс найден" : "класс НЕ найден"))"
}

func telewhiteLaunchReportText(failure: TelewhiteLaunchFailure, elapsed: Int, windowState: String) -> String {
    let fileManager = FileManager.default
    let info = Bundle.main.infoDictionary
    let version = (info?["CFBundleShortVersionString"] as? String) ?? "?"
    let build = (info?["CFBundleVersion"] as? String) ?? "?"
    let bundleId = Bundle.main.bundleIdentifier ?? "?"
    let home = NSHomeDirectory()

    let dateFormatter = DateFormatter()
    dateFormatter.locale = Locale(identifier: "en_US_POSIX")
    dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"

    let groupsKey = "com.apple.security.application-groups"
    let profileEntitlements = telewhiteLaunchProfileEntitlements()
    let signatureEntitlements = telewhiteLaunchSignatureEntitlements()
    let profileGroups = telewhiteLaunchStrings(profileEntitlements?[groupsKey]).sorted()
    let signatureGroups = telewhiteLaunchStrings(signatureEntitlements?[groupsKey]).sorted()

    // The same order AppDelegate tries them in, plus whatever only the signature names.
    var candidates: [String] = ["group.\(bundleId)"]
    for group in profileGroups + signatureGroups {
        if !candidates.contains(group) {
            candidates.append(group)
        }
    }
    var containers: [String: String] = [:]
    for candidate in candidates {
        if let url = fileManager.containerURL(forSecurityApplicationGroupIdentifier: candidate) {
            containers[candidate] = url.path
        }
    }
    let resolvedGroup = BuildConfig.telewhiteResolvedAppGroupName(bundleId)

    var dataBasePath: String?
    if let resolvedGroup = resolvedGroup, let url = fileManager.containerURL(forSecurityApplicationGroupIdentifier: resolvedGroup) {
        dataBasePath = url.path
    }
    #if TELEGRAM_SIDELOAD
    if dataBasePath == nil, let url = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
        dataBasePath = url.appendingPathComponent("TelegramSideloadGroup", isDirectory: true).path
    }
    #endif

    let privateRoots = telewhiteLaunchDataRoots(home: home)

    var lines: [String] = []

    lines.append("ЧТО СЛУЧИЛОСЬ")
    switch failure {
    case .missingContainer:
        lines.append("Подпись не дала приложению общую папку (app group). Сборка с расширениями хранит данные только в ней, поэтому запуск остановился. Раньше на этом месте был чёрный экран.")
        if profileEntitlements == nil {
            lines.append("В приложении нет файла embedded.mobileprovision или он не читается: без него Telewhite не знает, какие группы выдала подпись.")
        } else if profileGroups.isEmpty {
            lines.append("В профиле подписи нет ни одной группы.")
        } else {
            lines.append("Профиль называет группы (\(profileGroups.count)), но система не открыла ни одну.")
        }
        if privateRoots.isEmpty {
            lines.append("Данных Telegram в личной папке приложения тоже нет.")
        } else {
            lines.append("Данные Telegram нашлись в личной папке приложения (раздел ниже): прежнее приложение держало их там.")
        }
    case .windowNotShown:
        lines.append("Окно приложения не выведено на экран: сцена его не подключила или не показала. Это ошибка самой сборки (ядро 13.5 показывает окно через сцену), а не подписи.")
    case .stuck:
        lines.append("Папка с данными есть и окно на экране, но за \(elapsed) с в нём ничего не появилось. Где запуск встал, видно в логе и журнале ниже.")
    case .requested:
        lines.append("Отчёт открыт вручную: два скриншота подряд. Что видит само приложение, написано в строке «Окно» ниже.")
    }
    lines.append("Нажми «Копировать» и пришли этот текст в чат, где делали сборку.")

    lines.append("")
    lines.append("СБОРКА")
    lines.append("Telewhite \(version) (\(build)), bundle id \(bundleId)")
    lines.append("iOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
    #if TELEGRAM_SIDELOAD
    lines.append("Вариант: без расширений (sideload)")
    #else
    lines.append("Вариант: с расширениями")
    #endif
    lines.append("Расширения внутри: \(TelewhitePushJournal.bundledExtensions())")
    lines.append("Сцена в Info.plist: \(telewhiteLaunchSceneManifestSummary())")
    lines.append("Отчёт: \(dateFormatter.string(from: Date())), через \(elapsed) с после старта")
    lines.append("Окно: \(windowState)")

    lines.append("")
    lines.append("ПОДПИСЬ")
    lines.append("Профиль: \(TelewhitePushJournal.signingProfileSummary())")
    if let signatureEntitlements = signatureEntitlements {
        let appId = (signatureEntitlements["application-identifier"] as? String) ?? "нет"
        let aps = (signatureEntitlements["aps-environment"] as? String) ?? "нет"
        let keychainGroups = telewhiteLaunchStrings(signatureEntitlements["keychain-access-groups"])
        lines.append("В самой подписи: App ID \(appId); aps-environment: \(aps); app groups: \(signatureGroups.isEmpty ? "нет" : signatureGroups.joined(separator: ",")); keychain: \(keychainGroups.isEmpty ? "нет" : keychainGroups.joined(separator: ","))")
    } else {
        lines.append("В самой подписи: права прочитать не удалось")
    }

    lines.append("")
    lines.append("ОБЩИЕ ПАПКИ (APP GROUPS)")
    for candidate in candidates {
        if let path = containers[candidate] {
            lines.append("\(candidate): доступна. \(TelewhitePushJournal.describeDataRoot(path))")
            lines.append("  внутри: \(telewhiteLaunchListing(path, limit: 12))")
        } else {
            lines.append("\(candidate): нет доступа")
        }
    }
    lines.append("Приложение выбрало: \(resolvedGroup ?? "ни одну")")

    lines.append("")
    lines.append("ЛИЧНАЯ ПАПКА ПРИЛОЖЕНИЯ")
    if let attributes = try? fileManager.attributesOfItem(atPath: home + "/Library"), let created = attributes[.creationDate] as? Date {
        lines.append("Создана: \(dateFormatter.string(from: created))")
    }
    if privateRoots.isEmpty {
        lines.append("Папок telegram-data здесь нет")
    } else {
        for root in privateRoots {
            lines.append("\(telewhiteLaunchRelativePath(root, home: home)): \(TelewhitePushJournal.describeDataRoot(root))")
        }
    }
    lines.append("Свободно на диске: \(telewhiteLaunchFreeSpace(home))")
    lines.append("Documents: \(telewhiteLaunchListing(home + "/Documents", limit: 12))")
    lines.append("Library/Application Support: \(telewhiteLaunchListing(home + "/Library/Application Support", limit: 12))")

    if let dataBasePath = dataBasePath {
        lines.append("")
        lines.append("ПАПКА ДАННЫХ")
        let rootPath = dataBasePath + "/telegram-data"
        lines.append("telegram-data: \(telewhiteLaunchListing(rootPath, limit: 20))")
        lines.append("accounts-metadata: \(telewhiteLaunchListing(rootPath + "/accounts-metadata", limit: 20))")
        lines.append(contentsOf: telewhiteLaunchAccountLines(rootPath: rootPath))
        let criticalLog = telewhiteLaunchTelegramLog(dataBasePath: dataBasePath, prefix: "critlog-", headLines: 0, tailLines: 15)
        if !criticalLog.isEmpty {
            lines.append("")
            lines.append("ЛОГ TELEGRAM, КРИТИЧЕСКИЕ СТРОКИ")
            lines.append(contentsOf: criticalLog)
        }
        let fullLog = telewhiteLaunchTelegramLog(dataBasePath: dataBasePath, prefix: "log-", headLines: 25, tailLines: 40)
        if !fullLog.isEmpty {
            lines.append("")
            lines.append("ЛОГ TELEGRAM, НАЧАЛО И КОНЕЦ")
            lines.append(contentsOf: fullLog)
        }
    }

    let journalTail = telewhiteLaunchTail(TelewhitePushJournal.readAll(), lines: 25, lineLimit: 300)
    if !journalTail.isEmpty {
        lines.append("")
        lines.append("ЖУРНАЛ УВЕДОМЛЕНИЙ, КОНЕЦ")
        lines.append(contentsOf: journalTail)
    }

    return lines.joined(separator: "\n")
}
