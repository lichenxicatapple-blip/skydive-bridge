import Cocoa
import Foundation

private final class SinkWindowController: NSObject, NSApplicationDelegate {
    private let outputPath: String
    private let corner: String
    private var window: NSWindow!
    private var textView: NSTextView!

    init(outputPath: String, corner: String) {
        self.outputPath = outputPath
        self.corner = corner
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupEditMenu()

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let winWidth: CGFloat = 400
        let winHeight: CGFloat = 196

        let x: CGFloat
        let y: CGFloat
        switch corner {
        case "bottom-left":
            x = screenFrame.minX + 20
            y = screenFrame.minY + 24
        case "top-right":
            x = max(20, screenFrame.maxX - winWidth - 20)
            y = max(20, screenFrame.maxY - winHeight - 24)
        case "top-left":
            x = screenFrame.minX + 20
            y = max(20, screenFrame.maxY - winHeight - 24)
        default: // bottom-right
            x = max(20, screenFrame.maxX - winWidth - 20)
            y = max(20, screenFrame.minY + 24)
        }

        let winRect = NSRect(x: x, y: y, width: winWidth, height: winHeight)
        window = NSWindow(
            contentRect: winRect,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "Skydive 结果回传框"
        window.level = .floating
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let content = NSView(frame: NSRect(x: 0, y: 0, width: winWidth, height: winHeight))
        window.contentView = content

        let titleLabel = NSTextField(labelWithString: "请填入执行说明或数据，并点击下方对应状态提交：")
        titleLabel.font = NSFont.boldSystemFont(ofSize: 12)
        titleLabel.textColor = NSColor.labelColor
        titleLabel.frame = NSRect(x: 14, y: winHeight - 30, width: winWidth - 96, height: 18)
        content.addSubview(titleLabel)

        let pasteBtn = NSButton(title: "粘贴", target: self, action: #selector(handlePasteButton))
        pasteBtn.bezelStyle = .rounded
        pasteBtn.font = NSFont.systemFont(ofSize: 11.5)
        pasteBtn.frame = NSRect(x: winWidth - 76, y: winHeight - 34, width: 64, height: 24)
        pasteBtn.setAccessibilityLabel("粘贴剪贴板内容")
        content.addSubview(pasteBtn)

        let scrollView = NSScrollView(frame: NSRect(x: 14, y: 48, width: winWidth - 28, height: winHeight - 86))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder

        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: winWidth - 32, height: winHeight - 88))
        tv.isEditable = true
        tv.isSelectable = true
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        tv.textColor = NSColor.textColor
        tv.backgroundColor = NSColor.textBackgroundColor
        tv.autoresizingMask = [.width]
        tv.setAccessibilityLabel("Skydive 结果输入框")

        scrollView.documentView = tv
        content.addSubview(scrollView)
        self.textView = tv

        let failBtn = NSButton(title: "执行失败", target: self, action: #selector(handleFailed))
        failBtn.bezelStyle = .rounded
        if #available(macOS 11.0, *) {
            failBtn.bezelColor = NSColor.systemRed
        }
        failBtn.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        failBtn.frame = NSRect(x: 14, y: 8, width: 102, height: 32)
        failBtn.setAccessibilityLabel("执行失败")
        content.addSubview(failBtn)

        let blockedBtn = NSButton(title: "受阻/需确认", target: self, action: #selector(handleBlocked))
        blockedBtn.bezelStyle = .rounded
        if #available(macOS 11.0, *) {
            blockedBtn.bezelColor = NSColor.systemOrange
        }
        blockedBtn.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        blockedBtn.frame = NSRect(x: 124, y: 8, width: 118, height: 32)
        blockedBtn.setAccessibilityLabel("受阻或需确认")
        content.addSubview(blockedBtn)

        let successBtn = NSButton(title: "成功并提交", target: self, action: #selector(handleSuccess))
        successBtn.bezelStyle = .rounded
        successBtn.keyEquivalent = "\r"
        successBtn.keyEquivalentModifierMask = [.command]
        if #available(macOS 11.0, *) {
            successBtn.bezelColor = NSColor.systemBlue
        }
        successBtn.font = NSFont.boldSystemFont(ofSize: 13)
        successBtn.frame = NSRect(x: winWidth - 146, y: 8, width: 132, height: 32)
        successBtn.setAccessibilityLabel("成功并提交")
        content.addSubview(successBtn)

        window.initialFirstResponder = tv
        window.makeFirstResponder(tv)
        window.orderFrontRegardless()
    }

    private func setupEditMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApplication.shared.mainMenu = mainMenu
    }

    @objc private func handlePasteButton() {
        if let s = NSPasteboard.general.string(forType: .string) {
            textView.string = s
        }
    }

    @objc private func handleSuccess() {
        writeAndExit(status: "success")
    }

    @objc private func handleBlocked() {
        writeAndExit(status: "blocked")
    }

    @objc private func handleFailed() {
        writeAndExit(status: "failed")
    }

    private func writeAndExit(status: String) {
        let payload: [String: Any] = [
            "sink_status": status,
            "content": textView.string,
            "submitted_at": Date().timeIntervalSince1970,
        ]
        let tmpPath = outputPath + ".tmp"
        do {
            let data = try JSONSerialization.data(withJSONObject: payload, options: [])
            FileManager.default.createFile(atPath: tmpPath, contents: data, attributes: [.posixPermissions: 0o600])
            if FileManager.default.fileExists(atPath: outputPath) {
                try FileManager.default.removeItem(atPath: outputPath)
            }
            try FileManager.default.moveItem(atPath: tmpPath, toPath: outputPath)
        } catch {
            fputs("Failed writing sink output: \(error.localizedDescription)\n", stderr)
        }
        window.orderOut(nil)
        NSApplication.shared.terminate(nil)
    }
}

if CommandLine.arguments.contains("--version") {
    print("SkydiveSink 0.1.0")
    exit(0)
}

var outPath: String? = nil
var cornerArg = "bottom-right"
let args = CommandLine.arguments
var i = 1
while i < args.count {
    if args[i] == "--out", i + 1 < args.count {
        outPath = args[i + 1]
        i += 2
    } else if args[i] == "--corner", i + 1 < args.count {
        cornerArg = args[i + 1]
        i += 2
    } else {
        i += 1
    }
}

guard let finalOutPath = outPath, !finalOutPath.isEmpty else {
    fputs("Usage: SkydiveSink --out <output-json-path> [--corner bottom-right|bottom-left|top-right|top-left]\n", stderr)
    exit(2)
}

signal(SIGTERM) { _ in exit(0) }
signal(SIGINT) { _ in exit(0) }

private let app = NSApplication.shared
app.setActivationPolicy(.accessory)
private let controller = SinkWindowController(outputPath: finalOutPath, corner: cornerArg)
app.delegate = controller
app.run()
