import Foundation
import UIKit
import Display
import TelegramCore

// Telewhite: a launch that fails says why, on screen.
//
// Why it exists. A launch that cannot reach the interface used to leave a black window with the
// process alive. The best known case is upstream's "Error 2": the signing identity grants no app
// group this build can resolve, `didFinishLaunching` returns early, and the alert that should say
// so is presented on a window that is not on screen yet, so UIKit drops it. Re-signing the build
// that carries extensions with a certificate whose profile has no usable group ends exactly
// there. Any other stall before the first screen looks the same from outside.
//
// What it does. A timer on the main run loop watches the start of every launch. While the app is
// in the foreground and the main window shows nothing (no root controller, no presented
// controller, no upgrade splash, or the window itself is not on screen), it counts; past the
// limit a separate UIWindow shows a plain-text report: what the signature grants, which app
// groups resolve, where `telegram-data` folders exist, and the end of the push journal and of
// Telegram's own log. The text can be copied or shared. When the interface does appear, the
// report hides itself and the watch stops. Two screenshots in a row during the first three
// minutes open the same report by hand, for a launch that looks wrong although the app
// believes its interface is up.
//
// The watch starts from `application(_:willFinishLaunchingWithOptions:)`, which upstream's
// AppDelegate does not implement, so AppDelegate.swift stays untouched. The text of the report
// is put together in TelewhiteLaunchFacts.swift. If the main thread itself is blocked the timer
// cannot fire: a black screen with this file in the build means exactly that.

extension AppDelegate {
    @objc func application(_ application: UIApplication, willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        TelewhiteLaunchWatch.shared.start(appDelegate: self)
        return true
    }
}

private final class TelewhiteLaunchWatch: NSObject {
    static let shared = TelewhiteLaunchWatch()

    // Half-second ticks in the foreground with nothing on screen before the report is shown.
    // Without a data container `didFinishLaunching` has already returned and nothing else will
    // happen, so there is no reason to wait. Otherwise a slow start gets ten seconds.
    private static let ticksWithoutContainer = 2
    private static let ticksWhenStuck = 20
    // Two screenshots at most this far apart, at most this long after the start, open the
    // report by hand.
    private static let requestInterval: CFAbsoluteTime = 4.0
    private static let requestPeriod: CFAbsoluteTime = 180.0

    private weak var appDelegate: AppDelegate?
    private var timer: Foundation.Timer?
    private var started = false
    private var startTime: CFAbsoluteTime = 0.0
    private var foregroundTicks: Int = 0
    private var missingContainer: Bool?
    private var reportWindow: UIWindow?
    private var reportShownByWatch = false
    private var lastScreenshotTime: CFAbsoluteTime?

    func start(appDelegate: AppDelegate) {
        if self.started {
            return
        }
        self.started = true
        self.appDelegate = appDelegate
        self.startTime = CFAbsoluteTimeGetCurrent()
        let timer = Foundation.Timer(timeInterval: 0.5, target: self, selector: #selector(self.tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        NotificationCenter.default.addObserver(self, selector: #selector(self.screenshotTaken(_:)), name: UIApplication.userDidTakeScreenshotNotification, object: nil)
    }

    private func stop() {
        self.timer?.invalidate()
        self.timer = nil
    }

    private func hideReport() {
        guard let reportWindow = self.reportWindow else {
            return
        }
        self.reportWindow = nil
        self.reportShownByWatch = false
        reportWindow.isHidden = true
    }

    @objc private func tick() {
        guard let appDelegate = self.appDelegate else {
            self.stop()
            return
        }
        let windowIsShown = telewhiteLaunchWindowIsShown(appDelegate)
        if windowIsShown && telewhiteLaunchHasContent(appDelegate) {
            let elapsed = Int(CFAbsoluteTimeGetCurrent() - self.startTime)
            TelewhitePushJournal.log("app", "Интерфейс показан через \(elapsed) с после старта")
            if self.reportShownByWatch {
                self.hideReport()
            }
            self.stop()
            return
        }
        guard let scene = telewhiteLaunchScene(activeOnly: true) else {
            self.foregroundTicks = 0
            return
        }
        self.foregroundTicks += 1
        if self.reportWindow != nil {
            return
        }

        let missingContainer: Bool
        if let value = self.missingContainer {
            missingContainer = value
        } else {
            missingContainer = telewhiteLaunchDataContainerIsMissing()
            self.missingContainer = missingContainer
        }
        let limit = missingContainer ? TelewhiteLaunchWatch.ticksWithoutContainer : TelewhiteLaunchWatch.ticksWhenStuck
        if self.foregroundTicks < limit {
            return
        }

        let failure: TelewhiteLaunchFailure
        if missingContainer {
            failure = .missingContainer
        } else if !windowIsShown {
            failure = .windowNotShown
        } else {
            failure = .stuck
        }
        self.showReport(failure: failure, appDelegate: appDelegate, scene: scene)
    }

    @objc private func screenshotTaken(_ notification: Notification) {
        let now = CFAbsoluteTimeGetCurrent()
        if now - self.startTime > TelewhiteLaunchWatch.requestPeriod {
            NotificationCenter.default.removeObserver(self, name: UIApplication.userDidTakeScreenshotNotification, object: nil)
            return
        }
        guard let last = self.lastScreenshotTime, now - last <= TelewhiteLaunchWatch.requestInterval else {
            self.lastScreenshotTime = now
            return
        }
        self.lastScreenshotTime = nil
        if self.reportWindow != nil {
            return
        }
        guard let appDelegate = self.appDelegate, let scene = telewhiteLaunchScene(activeOnly: false) else {
            return
        }
        self.showReport(failure: .requested, appDelegate: appDelegate, scene: scene)
    }

    private func showReport(failure: TelewhiteLaunchFailure, appDelegate: AppDelegate, scene: UIWindowScene) {
        let elapsed = Int(CFAbsoluteTimeGetCurrent() - self.startTime)
        let text = telewhiteLaunchReportText(failure: failure, elapsed: elapsed, windowState: telewhiteLaunchWindowState(appDelegate))
        TelewhitePushJournal.log("app", "Отчёт о запуске показан через \(elapsed) с после старта (\(failure.journalName))")

        let controller = TelewhiteLaunchReportController(title: failure.title, text: text, closeAction: { [weak self] in
            guard let strongSelf = self else {
                return
            }
            if strongSelf.reportShownByWatch {
                strongSelf.stop()
            }
            strongSelf.hideReport()
        })
        let window = UIWindow(windowScene: scene)
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1.0)
        window.rootViewController = controller
        window.isHidden = false
        self.reportWindow = window
        self.reportShownByWatch = failure != .requested
    }
}

private final class TelewhiteLaunchReportController: UIViewController {
    private let reportTitle: String
    private let reportText: String
    private let closeAction: () -> Void

    private let titleLabel = UILabel()
    private let textView = UITextView()
    private let copyButton = UIButton(type: .system)
    private let shareButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)

    init(title: String, text: String, closeAction: @escaping () -> Void) {
        self.reportTitle = title
        self.reportText = text
        self.closeAction = closeAction

        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        self.view.backgroundColor = UIColor(white: 0.07, alpha: 1.0)

        self.titleLabel.text = self.reportTitle
        self.titleLabel.textColor = UIColor.white
        self.titleLabel.font = UIFont.boldSystemFont(ofSize: 20.0)
        self.titleLabel.numberOfLines = 0
        self.view.addSubview(self.titleLabel)

        self.textView.isEditable = false
        self.textView.alwaysBounceVertical = true
        self.textView.backgroundColor = UIColor(white: 0.14, alpha: 1.0)
        self.textView.textColor = UIColor(white: 0.93, alpha: 1.0)
        self.textView.font = UIFont.systemFont(ofSize: 13.0)
        self.textView.textContainerInset = UIEdgeInsets(top: 12.0, left: 8.0, bottom: 12.0, right: 8.0)
        self.textView.layer.cornerRadius = 12.0
        self.textView.text = self.reportText
        self.view.addSubview(self.textView)

        self.setupButton(self.copyButton, title: "Копировать", action: #selector(self.copyPressed))
        self.setupButton(self.shareButton, title: "Отправить", action: #selector(self.sharePressed))
        self.setupButton(self.closeButton, title: "Скрыть", action: #selector(self.closePressed))
    }

    private func setupButton(_ button: UIButton, title: String, action: Selector) {
        button.setTitle(title, for: .normal)
        button.setTitleColor(UIColor.white, for: .normal)
        button.titleLabel?.font = UIFont.systemFont(ofSize: 15.0, weight: .semibold)
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.backgroundColor = UIColor(red: 0.16, green: 0.55, blue: 0.93, alpha: 1.0)
        button.layer.cornerRadius = 10.0
        button.addTarget(self, action: action, for: .touchUpInside)
        self.view.addSubview(button)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        let bounds = self.view.bounds
        let insets = self.view.safeAreaInsets
        let sideInset: CGFloat = 16.0 + max(insets.left, insets.right)
        let width = max(0.0, bounds.width - sideInset * 2.0)

        let titleHeight = ceil(self.titleLabel.sizeThatFits(CGSize(width: width, height: 1000.0)).height)
        self.titleLabel.frame = CGRect(x: sideInset, y: insets.top + 12.0, width: width, height: titleHeight)

        let spacing: CGFloat = 8.0
        let buttonHeight: CGFloat = 46.0
        let buttonWidth = floor((width - spacing * 2.0) / 3.0)
        let buttonY = bounds.height - insets.bottom - 12.0 - buttonHeight
        self.copyButton.frame = CGRect(x: sideInset, y: buttonY, width: buttonWidth, height: buttonHeight)
        self.shareButton.frame = CGRect(x: sideInset + buttonWidth + spacing, y: buttonY, width: buttonWidth, height: buttonHeight)
        self.closeButton.frame = CGRect(x: sideInset + (buttonWidth + spacing) * 2.0, y: buttonY, width: buttonWidth, height: buttonHeight)

        let textY = insets.top + 12.0 + titleHeight + 12.0
        self.textView.frame = CGRect(x: sideInset, y: textY, width: width, height: max(0.0, buttonY - 12.0 - textY))
    }

    @objc private func copyPressed() {
        UIPasteboard.general.string = self.reportText
        self.copyButton.setTitle("Скопировано", for: .normal)
    }

    @objc private func sharePressed() {
        let controller = UIActivityViewController(activityItems: [self.reportText], applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = self.shareButton
        controller.popoverPresentationController?.sourceRect = self.shareButton.bounds
        self.present(controller, animated: true, completion: nil)
    }

    @objc private func closePressed() {
        self.closeAction()
    }
}

// The app's own window is on screen. On the 13.5 core it is attached to the scene and made
// visible by SceneDelegate, after `didFinishLaunching`.
private func telewhiteLaunchWindowIsShown(_ appDelegate: AppDelegate) -> Bool {
    guard let window = appDelegate.window else {
        return false
    }
    return !window.isHidden && window.windowScene != nil
}

// Something has been put into the window: the root controller (signed in), a presented
// controller (the sign-in flow is presented, not set as root) or the covering view (the
// "Optimizing…" splash of a database upgrade).
private func telewhiteLaunchHasContent(_ appDelegate: AppDelegate) -> Bool {
    guard let mainWindow = appDelegate.mainWindow else {
        return false
    }
    if mainWindow.viewController != nil || mainWindow.coveringView != nil {
        return true
    }
    var hasController = false
    mainWindow.forEachViewController({ _ in
        hasController = true
        return false
    })
    return hasController
}

// The scene to put the report into: the one in the foreground or, when asked by hand, any.
private func telewhiteLaunchScene(activeOnly: Bool) -> UIWindowScene? {
    var fallback: UIWindowScene?
    for scene in UIApplication.shared.connectedScenes {
        guard let windowScene = scene as? UIWindowScene else {
            continue
        }
        if windowScene.activationState == .foregroundActive {
            return windowScene
        }
        if fallback == nil || windowScene.activationState == .foregroundInactive {
            fallback = windowScene
        }
    }
    return activeOnly ? nil : fallback
}

private func telewhiteLaunchWindowState(_ appDelegate: AppDelegate) -> String {
    var parts: [String] = []
    if let window = appDelegate.window {
        parts.append("на экране: \(window.isHidden ? "нет" : "да")")
        parts.append("сцена: \(window.windowScene != nil ? "подключена" : "нет")")
        parts.append("главное: \(window.isKeyWindow ? "да" : "нет")")
        parts.append("размер: \(Int(window.bounds.width))x\(Int(window.bounds.height))")
    } else {
        parts.append("окна нет")
    }
    if let mainWindow = appDelegate.mainWindow {
        var controllers = 0
        mainWindow.forEachViewController({ _ in
            controllers += 1
            return true
        })
        parts.append("корневой экран: \(mainWindow.viewController != nil ? "есть" : "нет")")
        parts.append("заставка: \(mainWindow.coveringView != nil ? "есть" : "нет")")
        parts.append("экранов показано: \(controllers)")
    } else {
        parts.append("главное окно не создано")
    }
    var scenes: [String] = []
    for scene in UIApplication.shared.connectedScenes {
        var description: String
        switch scene.activationState {
        case .foregroundActive:
            description = "активна"
        case .foregroundInactive:
            description = "неактивна"
        case .background:
            description = "в фоне"
        case .unattached:
            description = "не подключена"
        @unknown default:
            description = "?"
        }
        if let delegate = scene.delegate {
            description += ", делегат \(String(describing: type(of: delegate)))"
        } else {
            description += ", делегата нет"
        }
        if let windowScene = scene as? UIWindowScene {
            description += ", окон \(windowScene.windows.count)"
        }
        scenes.append(description)
    }
    if scenes.isEmpty {
        parts.append("сцен: 0")
    } else {
        parts.append("сцен: \(scenes.count) (\(scenes.joined(separator: " | ")))")
    }
    parts.append("защищённые данные: \(UIApplication.shared.isProtectedDataAvailable ? "доступны" : "закрыты")")
    return parts.joined(separator: "; ")
}
