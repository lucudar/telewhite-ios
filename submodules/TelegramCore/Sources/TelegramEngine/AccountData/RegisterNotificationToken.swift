import Foundation
import SwiftSignalKit
import Postbox
internal import TelegramApi


public enum NotificationTokenType {
    case aps(encrypt: Bool)
    case voip
}

func _internal_unregisterNotificationToken(account: Account, token: Data, type: NotificationTokenType, otherAccountUserIds: [PeerId.Id]) -> Signal<Never, NoError> {
    let mappedType: Int32
    switch type {
        case .aps:
            mappedType = 1
        case .voip:
            mappedType = 9
    }
    return account.network.request(Api.functions.account.unregisterDevice(tokenType: mappedType, token: hexString(token), otherUids: otherAccountUserIds.map({ $0._internalGetInt64Value() })))
    |> retryRequest
    |> ignoreValues
}

func _internal_registerNotificationToken(account: Account, token: Data, type: NotificationTokenType, sandbox: Bool, otherAccountUserIds: [PeerId.Id], excludeMutedChats: Bool) -> Signal<Bool, NoError> {
    return masterNotificationsKey(account: account, ignoreDisabled: false)
    |> mapToSignal { masterKey -> Signal<Bool, NoError> in
        let mappedType: Int32
        var keyData = Data()
        switch type {
            case let .aps(encrypt):
                mappedType = 1
                if encrypt {
                    keyData = masterKey.data
                }
            case .voip:
                mappedType = 9
                keyData = masterKey.data
        }
        var flags: Int32 = 0
        if excludeMutedChats {
            flags |= 1 << 0
        }
        // Telewhite: «Журнал уведомлений». Stock code reports every error except
        // TOKEN_WAS_INVALIDATED as success, so a rejected token was invisible; the journal gets
        // the real answer per account. After a successful APNs registration it also records
        // which app the server binds this authorization to — pushes go out with that app's
        // certificate (docs/telewhite.md, «Пуши через унаследованную сессию»).
        let journalKind: String
        switch type {
        case .aps:
            journalKind = "APNs"
        case .voip:
            journalKind = "VoIP"
        }
        let journalAccount = TelewhitePushJournal.maskedId(account.peerId.id._internalGetInt64Value())
        let journalHasKey = !keyData.isEmpty
        return account.network.request(Api.functions.account.registerDevice(flags: flags, tokenType: mappedType, token: hexString(token), appSandbox: sandbox ? .boolTrue : .boolFalse, secret: Buffer(data: keyData), otherUids: otherAccountUserIds.map({ $0._internalGetInt64Value() })))
        |> map { _ -> Bool in
            TelewhitePushJournal.log("core", "Аккаунт \(journalAccount): сервер принял токен \(journalKind) (sandbox: \(sandbox ? "да" : "нет"), ключ шифрования: \(journalHasKey ? "есть" : "нет"), других аккаунтов: \(otherAccountUserIds.count))")
            if case .aps = type {
                let _ = (requestRecentAccountSessions(account: account)
                |> take(1)).start(next: { sessions, _ in
                    if let current = sessions.first(where: { $0.isCurrent }) {
                        TelewhitePushJournal.log("core", "Аккаунт \(journalAccount): сессия на сервере — «\(current.appName)» \(current.appVersion), api_id \(current.apiId)")
                    } else {
                        TelewhitePushJournal.log("core", "Аккаунт \(journalAccount): текущая сессия в списке сервера не найдена")
                    }
                })
            }
            return true
        }
        |> `catch` { error -> Signal<Bool, NoError> in
            TelewhitePushJournal.log("core", "Аккаунт \(journalAccount): сервер отклонил токен \(journalKind): \(error.errorCode) \(error.errorDescription ?? "")")
            if error.errorDescription == "TOKEN_WAS_INVALIDATED" {
                return .single(false)
            } else {
                return .single(true)
            }
        }
    }
}
