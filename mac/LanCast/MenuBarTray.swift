// Menu bar status item (tray) for LanCast.
// Uses NSStatusItem because the app runs a manual NSApplication/AppDelegate
// lifecycle. The icon is a dedicated single-color template image (TrayIcon
// asset, isTemplate = true) so macOS tints it for light/dark menu bars and
// selection highlight.
import AppKit
import Combine

@MainActor
final class MenuBarTray: NSObject, NSMenuDelegate {
    let statusItem: NSStatusItem
    let menu: NSMenu
    private let model: AppModel
    private let showWindow: () -> Void
    private let statusMenuItem = NSMenuItem(title: String(localized: "Status: Not Connected"), action: nil, keyEquivalent: "")
    private let toggleItem = NSMenuItem(title: String(localized: "Start Casting"), action: nil, keyEquivalent: "")
    private let showItem = NSMenuItem(title: String(localized: "Show Main Window"), action: nil, keyEquivalent: "")
    private let quitItem = NSMenuItem(title: String(localized: "Quit LanCast"), action: nil, keyEquivalent: "q")
    private var cancellables = Set<AnyCancellable>()

    init(model: AppModel, showWindow: @escaping () -> Void) {
        self.model = model
        self.showWindow = showWindow
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.menu = NSMenu()
        super.init()

        if let button = statusItem.button {
            let img = NSImage(named: "TrayIcon")
                ?? NSImage(systemSymbolName: "display", accessibilityDescription: "LanCast")
            img?.isTemplate = true
            if let img = img, img.size == .zero { img.size = NSSize(width: 18, height: 18) }
            button.image = img
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "LanCast"
            button.setAccessibilityLabel(String(localized: "LanCast Menu Bar"))
        }

        menu.autoenablesItems = false
        menu.delegate = self
        statusMenuItem.isEnabled = false
        toggleItem.target = self
        toggleItem.action = #selector(toggleSending(_:))
        showItem.target = self
        showItem.action = #selector(showMainWindow(_:))
        quitItem.target = self
        quitItem.action = #selector(quitApp(_:))
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        menu.addItem(toggleItem)
        menu.addItem(showItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        statusItem.menu = menu
        refresh()

        Publishers.MergeMany(
            model.$senderState.map { _ in () }.eraseToAnyPublisher(),
            model.$receiverState.map { _ in () }.eraseToAnyPublisher(),
            model.$isSending.map { _ in () }.eraseToAnyPublisher(),
            model.$role.map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in self?.refresh() }
        .store(in: &cancellables)
    }

    var statusTitle: String {
        if model.isSending {
            switch model.senderState {
            case .connecting, .needsPIN:
                return String(localized: "Status: Connecting")
            case .connected:
                return String(localized: "Status: Casting")
            default:
                return String(localized: "Status: Not Connected")
            }
        }
        if model.role == .receive {
            switch model.receiverState {
            case .receiving:
                return String(localized: "Status: Receiving")
            case .pairing:
                return String(localized: "Status: Connecting")
            default:
                break
            }
        }
        return String(localized: "Status: Not Connected")
    }

    func refresh() {
        statusMenuItem.title = statusTitle
        toggleItem.title = model.isSending ? String(localized: "Stop Casting") : String(localized: "Start Casting")
        statusItem.button?.toolTip = String(format: String(localized: "LanCast · %@"), statusTitle)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
    }

    @objc func toggleSending(_ sender: Any?) {
        if model.isSending {
            model.stopSending()
        } else {
            if model.role != .send { model.setRole(.send) }
            model.startSending()
        }
        refresh()
    }

    @objc func showMainWindow(_ sender: Any?) {
        showWindow()
    }

    @objc func quitApp(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    // MARK: - Test helpers (used by --self-test-tray)

    func openMenuForTest() {
        refresh()
        statusItem.button?.performClick(nil)
    }

    func itemIndex(titled title: String) -> Int? {
        menu.items.firstIndex { !$0.isSeparatorItem && $0.title == title }
    }

    func performItemForTest(titled title: String) -> Bool {
        refresh()
        guard let idx = itemIndex(titled: title) else { return false }
        menu.performActionForItem(at: idx)
        return true
    }
}
