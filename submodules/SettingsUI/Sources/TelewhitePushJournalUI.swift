import Foundation
import UIKit
import AccountContext
import TelegramCore

// Telewhite: actions for the «Журнал уведомлений» row in Mods → Developer. Plain UIKit
// controllers through `presentNativeController`, the same route TelewhiteColorPicker takes:
// the journal is a text file for whoever debugs pushes, so the system share sheet (Files,
// AirDrop, a Telegram chat) is the natural way out.
func telewhitePresentPushJournalActions(context: AccountContext, isRussian: Bool) {
    func text(_ en: String, _ ru: String) -> String {
        return isRussian ? ru : en
    }

    let size = TelewhitePushJournal.fileSize()
    let message: String
    if size == 0 {
        message = text("The journal is empty. It fills up as the app starts, registers for pushes and receives them.", "Журнал пуст. Он заполняется при запуске, регистрации пушей и их получении.")
    } else {
        message = text("No message text is recorded — only states, error codes and the last digits of identifiers.", "Текст сообщений не записывается — только состояния, коды ошибок и последние цифры идентификаторов.")
    }

    let alert = UIAlertController(title: text("Push Journal", "Журнал уведомлений"), message: message, preferredStyle: .alert)
    if size > 0 {
        alert.addAction(UIAlertAction(title: text("Share File", "Поделиться файлом"), style: .default, handler: { _ in
            guard let path = TelewhitePushJournal.filePath else {
                return
            }
            // A copy with a .txt name: chats and Files preview it, and the journal can keep
            // growing while the copy is being sent.
            let exportUrl = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("telewhite-push-journal.txt")
            let _ = try? FileManager.default.removeItem(at: exportUrl)
            do {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: exportUrl)
            } catch {
                return
            }
            // After the alert has finished dismissing; presenting during its dismissal is
            // silently dropped by UIKit.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: {
                let activity = UIActivityViewController(activityItems: [exportUrl], applicationActivities: nil)
                if let popover = activity.popoverPresentationController, let window = context.sharedContext.applicationBindings.getTopWindow() {
                    popover.sourceView = window
                    popover.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 1.0, height: 1.0)
                    popover.permittedArrowDirections = []
                }
                context.sharedContext.applicationBindings.presentNativeController(activity)
            })
        }))
        alert.addAction(UIAlertAction(title: text("Copy Text", "Скопировать текст"), style: .default, handler: { _ in
            UIPasteboard.general.string = TelewhitePushJournal.readAll()
        }))
        alert.addAction(UIAlertAction(title: text("Clear", "Очистить"), style: .destructive, handler: { _ in
            TelewhitePushJournal.clear()
            TelewhitePushJournal.log("app", "Журнал очищен вручную")
        }))
    }
    alert.addAction(UIAlertAction(title: text("Close", "Закрыть"), style: .cancel, handler: nil))
    context.sharedContext.applicationBindings.presentNativeController(alert)
}

func telewhitePushJournalLabel(isRussian: Bool) -> String {
    let size = TelewhitePushJournal.fileSize()
    if size == 0 {
        return isRussian ? "Пусто" : "Empty"
    }
    let kilobytes = max(1, (size + 1023) / 1024)
    return isRussian ? "\(kilobytes) КБ — нажмите, чтобы отправить" : "\(kilobytes) KB — tap to share"
}
