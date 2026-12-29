import ApplicationServices
import Cocoa
import CoreGraphics
import Darwin
import Foundation

// MARK: - Security & Scope Constants

private let kBridgeVersion = "0.1.0"
private let kAllowedBundles: Set<String> = [
    "com.openai.sky.dive",
    "com.openai.codex",
]
private let kDefaultSkydiveAppPath = (NSHomeDirectory() as NSString).appendingPathComponent(".codex/skydive/Skydive.app")
private let kDefaultChatGPTAppPath = "/Applications/ChatGPT.app"

private let kSecurityProcessNames: Set<String> = [
    "SecurityAgent",
    "CoreServicesUIAgent",
    "UserNotificationCenter",
    "universalAccessAuthWarn",
]

private let kBlockedFrontmostBundles: Set<String> = [
    "com.apple.SecurityAgent",
    "com.apple.CoreServicesUIAgent",
    "com.apple.UserNotificationCenter",
    "com.apple.accessibility.universalAccessAuthWarn",
    "com.openai.sky.CUAService",
    "com.openai.sky.CUAService.AuthorizationPluginInstaller",
]

private let kAllowedWritableAttributes: Set<String> = [
    "AXValue",
    "AXFocused",
    "AXSelected",
    "AXMain",
    "AXMinimized",
    "AXFrontmost",
    "AXManualAccessibility",
    "AXEnhancedUserInterface",
]

// MARK: - Socket Path Helper

private func resolveSocketPath() -> String {
    if let envPath = ProcessInfo.processInfo.environment["SKYDIVE_BRIDGE_SOCK"], !envPath.isEmpty {
        return envPath
    }
    let fm = FileManager.default
    let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    let dir = appSupport.appendingPathComponent("SkydiveBridge", isDirectory: true)
    let candidate = dir.appendingPathComponent("bridge.sock").path
    if candidate.utf8.count <= 96 {
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir.path, 0o700)
        return candidate
    }
    let fallbackDir = "/tmp/skydivebridge-\(getuid())"
    try? fm.createDirectory(atPath: fallbackDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    chmod(fallbackDir, 0o700)
    return "\(fallbackDir)/bridge.sock"
}

private func isExistingInstanceAlive(socketPath: String) -> Bool {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    if fd < 0 { return false }
    defer { close(fd) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8CString)
    guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
            for (i, b) in pathBytes.enumerated() { dst[i] = b }
        }
    }
    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            connect(fd, sa, addrLen)
        }
    }
    if connected != 0 { return false }

    let ping = "{\"method\":\"ping\"}\n"
    _ = ping.withCString { write(fd, $0, strlen($0)) }
    var buf = [UInt8](repeating: 0, count: 512)
    let n = read(fd, &buf, buf.count)
    if n > 0, let s = String(bytes: buf[0..<n], encoding: .utf8), s.contains("\"ok\":true") {
        return true
    }
    return false
}

// MARK: - Security Dialog Guard (Minimal, Non-Intrusive)

private func checkFrontmostSecurityDialog() -> String? {
    if let front = NSWorkspace.shared.frontmostApplication,
       let bid = front.bundleIdentifier,
       kBlockedFrontmostBundles.contains(bid) {
        return "Blocked: system security/permission dialog is frontmost (\(bid)). Complete or dismiss it manually."
    }
    return nil
}

private func visibleSecurityWindows() -> [[String: Any]] {
    let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
    var results: [[String: Any]] = []
    guard let winList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return results
    }
    for win in winList {
        let owner = (win[kCGWindowOwnerName as String] as? String) ?? ""
        let layer = (win[kCGWindowLayer as String] as? Int) ?? 0
        let alpha = (win[kCGWindowAlpha as String] as? Double) ?? 1.0
        guard alpha > 0.01, layer >= 0, kSecurityProcessNames.contains(owner) else { continue }
        guard let bounds = win[kCGWindowBounds as String] as? [String: Any],
              let w = bounds["Width"] as? Double,
              let h = bounds["Height"] as? Double,
              w > 40 && h > 40 else { continue }
        let ownerPid = (win[kCGWindowOwnerPID as String] as? Int) ?? -1
        results.append([
            "ownerName": owner,
            "ownerPid": ownerPid,
            "windowNumber": (win[kCGWindowNumber as String] as? Int) ?? 0,
            "layer": layer,
            "alpha": alpha,
            "bounds": bounds,
            "isFrontmost": ownerPid == Int(frontPid),
        ])
    }
    return results
}

private func checkClickPointBlocked(_ targetPoint: CGPoint, targetPid: pid_t) -> String? {
    if let frontBlock = checkFrontmostSecurityDialog() {
        return frontBlock
    }
    guard let winList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    // Front-to-back scan: block only if a visible security window sits in front of the target app at targetPoint.
    for win in winList {
        let layer = (win[kCGWindowLayer as String] as? Int) ?? 0
        let alpha = (win[kCGWindowAlpha as String] as? Double) ?? 1.0
        guard alpha > 0.01, layer >= 0 else { continue }
        guard let bounds = win[kCGWindowBounds as String] as? [String: Any],
              let x = bounds["X"] as? Double,
              let y = bounds["Y"] as? Double,
              let w = bounds["Width"] as? Double,
              let h = bounds["Height"] as? Double else { continue }
        let rect = CGRect(x: x, y: y, width: w, height: h)
        guard rect.contains(targetPoint) else { continue }

        let ownerPid = (win[kCGWindowOwnerPID as String] as? Int) ?? -1
        if ownerPid == Int(targetPid) {
            return nil
        }
        let owner = (win[kCGWindowOwnerName as String] as? String) ?? ""
        if kSecurityProcessNames.contains(owner) && w > 40 && h > 40 {
            let winNum = (win[kCGWindowNumber as String] as? Int) ?? 0
            return "Blocked: macOS security/authorization window (\(owner), pid=\(ownerPid), win=\(winNum)) covers the click target. Complete it manually first."
        }
    }
    return nil
}

// MARK: - Process & App Lookup (Strict Allowlist)

private func findRunningApp(bundleId: String) throws -> NSRunningApplication {
    guard kAllowedBundles.contains(bundleId) else {
        throw NSError(domain: "SkydiveBridge", code: 403, userInfo: [
            NSLocalizedDescriptionKey: "Bundle ID '\(bundleId)' is outside the allowed scope \(Array(kAllowedBundles))."
        ])
    }
    let matches = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == bundleId && !$0.isTerminated }
    if let active = matches.first(where: { $0.isActive }) ?? matches.first {
        return active
    }
    throw NSError(domain: "SkydiveBridge", code: 404, userInfo: [
        NSLocalizedDescriptionKey: "Application '\(bundleId)' is not currently running."
    ])
}

// MARK: - AX Helpers

private func axCopyAttr(_ element: AXUIElement, _ attr: String) -> CFTypeRef? {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
    if err == .success, let v = value {
        return v
    }
    return nil
}

private func axToElementArray(_ ref: CFTypeRef?) -> [AXUIElement] {
    guard let ref = ref else { return [] }
    if CFGetTypeID(ref) == AXUIElementGetTypeID() {
        return [unsafeBitCast(ref, to: AXUIElement.self)]
    }
    if let arr = ref as? [AnyObject] {
        var out: [AXUIElement] = []
        for item in arr {
            if CFGetTypeID(item) == AXUIElementGetTypeID() {
                out.append(unsafeBitCast(item, to: AXUIElement.self))
            }
        }
        return out
    }
    return []
}

private func axFormatValue(_ ref: CFTypeRef?, maxLen: Int = 2000) -> Any {
    guard let ref = ref else { return NSNull() }
    let tid = CFGetTypeID(ref)
    if tid == CFStringGetTypeID() {
        let s = ref as! String
        if s.count > maxLen {
            return String(s.prefix(maxLen)) + "...(truncated)"
        }
        return s
    }
    if tid == CFBooleanGetTypeID() {
        return CFBooleanGetValue((ref as! CFBoolean))
    }
    if tid == CFNumberGetTypeID() {
        let num = ref as! NSNumber
        let d = num.doubleValue
        if d.isNaN || d.isInfinite {
            return NSNull()
        }
        return num
    }
    if tid == AXValueGetTypeID() {
        let axVal = unsafeBitCast(ref, to: AXValue.self)
        let vType = AXValueGetType(axVal)
        func clean(_ v: CGFloat) -> Any {
            let d = Double(v)
            return (d.isNaN || d.isInfinite) ? NSNull() : d
        }
        switch vType {
        case .cgPoint:
            var pt = CGPoint.zero
            AXValueGetValue(axVal, .cgPoint, &pt)
            return ["x": clean(pt.x), "y": clean(pt.y)]
        case .cgSize:
            var sz = CGSize.zero
            AXValueGetValue(axVal, .cgSize, &sz)
            return ["w": clean(sz.width), "h": clean(sz.height)]
        case .cgRect:
            var rect = CGRect.zero
            AXValueGetValue(axVal, .cgRect, &rect)
            return ["x": clean(rect.origin.x), "y": clean(rect.origin.y), "w": clean(rect.size.width), "h": clean(rect.size.height)]
        case .cfRange:
            var rng = CFRange(location: 0, length: 0)
            AXValueGetValue(axVal, .cfRange, &rng)
            return ["location": rng.location, "length": rng.length]
        default:
            return String(describing: axVal)
        }
    }
    if let arr = ref as? [AnyObject] {
        if arr.allSatisfy({ CFGetTypeID($0) == CFStringGetTypeID() }) {
            return arr.compactMap { $0 as? String }
        }
        return "<array:\(arr.count)>"
    }
    return String(describing: ref)
}

private func serializeElementNode(
    _ element: AXUIElement,
    path: String,
    depth: Int,
    maxDepth: Int,
    isRoot: Bool,
    includeMenuBar: Bool,
    visited: inout Set<CFHashCode>
) -> [String: Any] {
    var node: [String: Any] = ["path": path]
    let hash = CFHash(element)
    let alreadyVisited = visited.contains(hash)
    visited.insert(hash)

    let scalarAttrs = [
        "AXRole",
        "AXSubrole",
        "AXRoleDescription",
        "AXTitle",
        "AXDescription",
        "AXIdentifier",
        "AXValue",
        "AXPlaceholderValue",
        "AXHelp",
        "AXEnabled",
        "AXFocused",
        "AXSelected",
        "AXMain",
        "AXMinimized",
        "AXPosition",
        "AXSize",
        "AXDOMIdentifier",
        "AXDOMClassList",
    ]

    for attr in scalarAttrs {
        if let raw = axCopyAttr(element, attr) {
            let formatted = axFormatValue(raw)
            if !(formatted is NSNull) {
                if let s = formatted as? String, s.isEmpty, attr != "AXValue" {
                    continue
                }
                node[attr] = formatted
            }
        }
    }

    var actionNames: CFArray?
    if AXUIElementCopyActionNames(element, &actionNames) == .success,
       let actions = actionNames as? [String],
       !actions.isEmpty {
        node["actions"] = actions
    }

    if alreadyVisited || depth >= maxDepth {
        if alreadyVisited { node["cycleRef"] = true }
        return node
    }

    var childGroups: [String] = []
    if isRoot {
        childGroups.append("AXWindows")
        childGroups.append("AXExtrasMenuBar")
        if includeMenuBar {
            childGroups.append("AXMenuBar")
        }
        childGroups.append("AXChildren")
    } else {
        childGroups.append("AXChildren")
        childGroups.append("AXContents")
    }

    var childrenOut: [[String: Any]] = []
    for group in childGroups {
        let elems = axToElementArray(axCopyAttr(element, group))
        for (idx, child) in elems.enumerated() {
            let childHash = CFHash(child)
            if !isRoot && group == "AXContents" && visited.contains(childHash) {
                continue
            }
            if !isRoot, let cRole = axCopyAttr(child, "AXRole") as? String, cRole == "AXApplication" {
                continue
            }
            let childPath = path.isEmpty ? "\(group)[\(idx)]" : "\(path)/\(group)[\(idx)]"
            let serialized = serializeElementNode(
                child,
                path: childPath,
                depth: depth + 1,
                maxDepth: maxDepth,
                isRoot: false,
                includeMenuBar: includeMenuBar,
                visited: &visited
            )
            childrenOut.append(serialized)
        }
    }
    if !childrenOut.isEmpty {
        node["children"] = childrenOut
    }
    return node
}

private func resolveElementByPath(root: AXUIElement, path: String) throws -> AXUIElement {
    if path.isEmpty { return root }
    let segments = path.split(separator: "/").map(String.init)
    var current = root
    for seg in segments {
        guard let openBracket = seg.firstIndex(of: "["),
              let closeBracket = seg.firstIndex(of: "]"),
              openBracket < closeBracket else {
            throw NSError(domain: "SkydiveBridge", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Invalid path segment '\(seg)'. Expected Attr[index]."
            ])
        }
        let attrName = String(seg[..<openBracket])
        let idxStr = String(seg[seg.index(after: openBracket)..<closeBracket])
        guard let idx = Int(idxStr), idx >= 0 else {
            throw NSError(domain: "SkydiveBridge", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Invalid index in segment '\(seg)'."
            ])
        }
        let elems = axToElementArray(axCopyAttr(current, attrName))
        guard idx < elems.count else {
            throw NSError(domain: "SkydiveBridge", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "Segment '\(seg)' out of range (found \(elems.count) elements)."
            ])
        }
        current = elems[idx]
    }
    return current
}

// MARK: - Key Event Helpers

private func parseEventFlags(_ names: [String]) -> CGEventFlags {
    var flags: CGEventFlags = []
    for n in names {
        switch n.lowercased() {
        case "command", "cmd": flags.insert(.maskCommand)
        case "control", "ctrl": flags.insert(.maskControl)
        case "option", "alt": flags.insert(.maskAlternate)
        case "shift": flags.insert(.maskShift)
        case "fn", "secondaryfn": flags.insert(.maskSecondaryFn)
        default: break
        }
    }
    return flags
}

private func postKeyStroke(keyCode: CGKeyCode, flags: CGEventFlags, targetPid: pid_t?) throws {
    if targetPid == nil, let blockMsg = checkFrontmostSecurityDialog() {
        throw NSError(domain: "SkydiveBridge", code: 423, userInfo: [NSLocalizedDescriptionKey: blockMsg])
    }
    guard let src = CGEventSource(stateID: .hidSystemState),
          let keyDown = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
          let keyUp = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
        throw NSError(domain: "SkydiveBridge", code: 500, userInfo: [
            NSLocalizedDescriptionKey: "Failed to construct CGEvent keyboard event."
        ])
    }
    keyDown.flags = flags
    keyUp.flags = flags

    if let pid = targetPid {
        keyDown.postToPid(pid)
        usleep(25_000)
        keyUp.postToPid(pid)
    } else {
        keyDown.post(tap: .cghidEventTap)
        usleep(25_000)
        keyUp.post(tap: .cghidEventTap)
    }
}

// MARK: - RPC Dispatcher (Runs on Main Thread)

private func handleRequest(_ req: [String: Any]) -> [String: Any] {
    let method = (req["method"] as? String) ?? ""
    let params = (req["params"] as? [String: Any]) ?? [:]

    do {
        switch method {
        case "ping":
            return ["ok": true, "result": ["pong": true, "version": kBridgeVersion, "trusted": AXIsProcessTrusted()]]

        case "status":
            let trusted = AXIsProcessTrusted()
            var appsInfo: [[String: Any]] = []
            var allowedPids: Set<Int> = []
            for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
                if let bid = app.bundleIdentifier, kAllowedBundles.contains(bid) {
                    allowedPids.insert(Int(app.processIdentifier))
                    appsInfo.append([
                        "bundleId": bid,
                        "pid": app.processIdentifier,
                        "name": app.localizedName ?? "",
                        "isActive": app.isActive,
                        "isHidden": app.isHidden,
                        "isFinishedLaunching": app.isFinishedLaunching,
                        "executablePath": app.executableURL?.path ?? "",
                    ])
                }
            }
            var windowsInfo: [[String: Any]] = []
            if let winList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
                for win in winList {
                    if let ownerPid = win[kCGWindowOwnerPID as String] as? Int, allowedPids.contains(ownerPid) {
                        let isOnscreen = (win[kCGWindowIsOnscreen as String] as? Bool) ?? false
                        let layer = (win[kCGWindowLayer as String] as? Int) ?? 0
                        let alpha = (win[kCGWindowAlpha as String] as? Double) ?? 1.0
                        let bounds = (win[kCGWindowBounds as String] as? [String: Any]) ?? [:]
                        let title = (win[kCGWindowName as String] as? String) ?? ""
                        let ownerName = (win[kCGWindowOwnerName as String] as? String) ?? ""
                        if isOnscreen {
                            windowsInfo.append([
                                "ownerPid": ownerPid,
                                "ownerName": ownerName,
                                "windowNumber": (win[kCGWindowNumber as String] as? Int) ?? 0,
                                "title": title,
                                "layer": layer,
                                "alpha": alpha,
                                "bounds": bounds,
                            ])
                        }
                    }
                }
            }
            return [
                "ok": true,
                "result": [
                    "version": kBridgeVersion,
                    "trusted": trusted,
                    "bridgePid": getpid(),
                    "bridgeBundlePath": Bundle.main.bundlePath,
                    "frontmostBundleId": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "",
                    "securityBlock": checkFrontmostSecurityDialog() as Any,
                    "securityBlockWindows": visibleSecurityWindows(),
                    "apps": appsInfo,
                    "onscreenWindows": windowsInfo,
                ]
            ]

        case "request_trust":
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let opts = [promptKey: true] as CFDictionary
            let trusted = AXIsProcessTrustedWithOptions(opts)
            let openSettings = (params["openSettings"] as? Bool) ?? true
            if !trusted && openSettings {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }
            return [
                "ok": true,
                "result": [
                    "trusted": trusted,
                    "bridgeBundlePath": Bundle.main.bundlePath,
                ]
            ]

        case "launch_app":
            let bundleId = (params["bundleId"] as? String) ?? "com.openai.sky.dive"
            guard kAllowedBundles.contains(bundleId) else {
                throw NSError(domain: "SkydiveBridge", code: 403, userInfo: [
                    NSLocalizedDescriptionKey: "Bundle ID '\(bundleId)' is not in allowlist."
                ])
            }
            let defaultPath = (bundleId == "com.openai.sky.dive") ? kDefaultSkydiveAppPath : kDefaultChatGPTAppPath
            let appURL: URL
            if let resolved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
                appURL = resolved
            } else {
                appURL = URL(fileURLWithPath: defaultPath)
            }
            let activate = (params["activate"] as? Bool) ?? true
            let hide = (params["hide"] as? Bool) ?? false
            let config = NSWorkspace.OpenConfiguration()
            config.activates = activate
            config.hides = hide

            let sem = DispatchSemaphore(value: 0)
            var launchedPid: pid_t = 0
            var launchErr: Error?
            // Use async completion off a helper queue while pumping RunLoop briefly if needed
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { runningApp, err in
                if let runningApp = runningApp {
                    launchedPid = runningApp.processIdentifier
                }
                launchErr = err
                sem.signal()
            }
            let deadline = Date().addingTimeInterval(5.0)
            while sem.wait(timeout: .now()) == .timedOut && Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            if let err = launchErr {
                throw err
            }
            return ["ok": true, "result": ["bundleId": bundleId, "pid": launchedPid, "appPath": appURL.path]]

        case "activate_app":
            let bundleId = (params["bundleId"] as? String) ?? "com.openai.sky.dive"
            let app = try findRunningApp(bundleId: bundleId)
            if app.isHidden {
                app.unhide()
            }
            let activated = app.activate(options: [.activateAllWindows])
            return ["ok": true, "result": ["bundleId": bundleId, "pid": app.processIdentifier, "activated": activated]]

        case "dump_tree":
            guard AXIsProcessTrusted() else {
                throw NSError(domain: "SkydiveBridge", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "AXIsProcessTrusted() is false. Grant Accessibility permission to SkydiveBridge.app first."
                ])
            }
            let bundleId = (params["bundleId"] as? String) ?? "com.openai.sky.dive"
            let maxDepth = min(max((params["maxDepth"] as? Int) ?? 12, 1), 30)
            let includeMenuBar = (params["includeMenuBar"] as? Bool) ?? false
            let app = try findRunningApp(bundleId: bundleId)
            let root = AXUIElementCreateApplication(app.processIdentifier)

            var visited = Set<CFHashCode>()
            let tree = serializeElementNode(
                root,
                path: "",
                depth: 0,
                maxDepth: maxDepth,
                isRoot: true,
                includeMenuBar: includeMenuBar,
                visited: &visited
            )

            var focusedSummary: Any = NSNull()
            if let focusedRef = axCopyAttr(root, kAXFocusedUIElementAttribute),
               CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
                let focusedElem = unsafeBitCast(focusedRef, to: AXUIElement.self)
                var fVisited = Set<CFHashCode>()
                focusedSummary = serializeElementNode(
                    focusedElem,
                    path: "<focused>",
                    depth: 0,
                    maxDepth: 1,
                    isRoot: false,
                    includeMenuBar: false,
                    visited: &fVisited
                )
            }

            return [
                "ok": true,
                "result": [
                    "bundleId": bundleId,
                    "pid": app.processIdentifier,
                    "isActive": app.isActive,
                    "focusedElement": focusedSummary,
                    "tree": tree,
                ]
            ]

        case "perform_action":
            guard AXIsProcessTrusted() else {
                throw NSError(domain: "SkydiveBridge", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Accessibility permission not granted."
                ])
            }
            let bundleId = (params["bundleId"] as? String) ?? "com.openai.sky.dive"
            guard let path = params["path"] as? String,
                  let action = params["action"] as? String else {
                throw NSError(domain: "SkydiveBridge", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Missing 'path' or 'action'."
                ])
            }
            let app = try findRunningApp(bundleId: bundleId)
            let root = AXUIElementCreateApplication(app.processIdentifier)
            let elem = try resolveElementByPath(root: root, path: path)
            let err = AXUIElementPerformAction(elem, action as CFString)
            guard err == .success else {
                throw NSError(domain: "SkydiveBridge", code: Int(err.rawValue), userInfo: [
                    NSLocalizedDescriptionKey: "AXUIElementPerformAction('\(action)') failed with AXError \(err.rawValue)."
                ])
            }
            return ["ok": true, "result": ["performed": action, "path": path]]

        case "set_attribute":
            guard AXIsProcessTrusted() else {
                throw NSError(domain: "SkydiveBridge", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Accessibility permission not granted."
                ])
            }
            let bundleId = (params["bundleId"] as? String) ?? "com.openai.sky.dive"
            guard let path = params["path"] as? String,
                  let attribute = params["attribute"] as? String else {
                throw NSError(domain: "SkydiveBridge", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Missing 'path' or 'attribute'."
                ])
            }
            guard kAllowedWritableAttributes.contains(attribute) else {
                throw NSError(domain: "SkydiveBridge", code: 403, userInfo: [
                    NSLocalizedDescriptionKey: "Attribute '\(attribute)' is not in writable allowlist."
                ])
            }
            let app = try findRunningApp(bundleId: bundleId)
            let root = AXUIElementCreateApplication(app.processIdentifier)
            let elem = try resolveElementByPath(root: root, path: path)

            let rawVal = params["value"]
            let cfVal: CFTypeRef
            if let s = rawVal as? String {
                cfVal = s as CFString
            } else if let b = rawVal as? Bool {
                cfVal = b ? kCFBooleanTrue : kCFBooleanFalse
            } else if let n = rawVal as? NSNumber {
                cfVal = n
            } else {
                throw NSError(domain: "SkydiveBridge", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Unsupported value type for set_attribute."
                ])
            }

            let err = AXUIElementSetAttributeValue(elem, attribute as CFString, cfVal)
            guard err == .success else {
                throw NSError(domain: "SkydiveBridge", code: Int(err.rawValue), userInfo: [
                    NSLocalizedDescriptionKey: "AXUIElementSetAttributeValue('\(attribute)') failed with AXError \(err.rawValue)."
                ])
            }
            return ["ok": true, "result": ["attribute": attribute, "path": path]]

        case "get_attribute":
            guard AXIsProcessTrusted() else {
                throw NSError(domain: "SkydiveBridge", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Accessibility permission not granted."
                ])
            }
            let bundleId = (params["bundleId"] as? String) ?? "com.openai.sky.dive"
            let path = (params["path"] as? String) ?? ""
            let attribute = (params["attribute"] as? String) ?? "AXValue"
            let maxLen = (params["maxLen"] as? Int) ?? 32000
            let app = try findRunningApp(bundleId: bundleId)
            let root = AXUIElementCreateApplication(app.processIdentifier)
            let elem = try resolveElementByPath(root: root, path: path)
            let val = axFormatValue(axCopyAttr(elem, attribute), maxLen: maxLen)
            return ["ok": true, "result": ["path": path, "attribute": attribute, "value": val]]

        case "send_key":
            guard AXIsProcessTrusted() else {
                throw NSError(domain: "SkydiveBridge", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Accessibility permission not granted."
                ])
            }
            guard let keyCodeInt = params["keyCode"] as? Int else {
                throw NSError(domain: "SkydiveBridge", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Missing integer 'keyCode'."
                ])
            }
            let flagNames = (params["flags"] as? [String]) ?? []
            let mode = (params["mode"] as? String) ?? "pid"
            let repeatCount = min(max((params["repeat"] as? Int) ?? 1, 1), 5)
            let intervalMs = min(max((params["intervalMs"] as? Int) ?? 80, 10), 1000)

            var targetPid: pid_t? = nil
            if mode == "pid" {
                let bundleId = (params["bundleId"] as? String) ?? "com.openai.sky.dive"
                let app = try findRunningApp(bundleId: bundleId)
                targetPid = app.processIdentifier
            } else if mode == "hid" {
                if let requiredFront = params["requireFrontmostBundleId"] as? String, !requiredFront.isEmpty {
                    guard kAllowedBundles.contains(requiredFront) else {
                        throw NSError(domain: "SkydiveBridge", code: 403, userInfo: [
                            NSLocalizedDescriptionKey: "requireFrontmostBundleId must be in allowlist."
                        ])
                    }
                    let currentFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
                    guard currentFront == requiredFront else {
                        throw NSError(domain: "SkydiveBridge", code: 409, userInfo: [
                            NSLocalizedDescriptionKey: "Expected frontmost '\(requiredFront)', got '\(currentFront)'."
                        ])
                    }
                }
            } else {
                throw NSError(domain: "SkydiveBridge", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Invalid mode '\(mode)'. Expected 'pid' or 'hid'."
                ])
            }

            let flags = parseEventFlags(flagNames)
            for i in 0..<repeatCount {
                try postKeyStroke(keyCode: CGKeyCode(keyCodeInt), flags: flags, targetPid: targetPid)
                if i + 1 < repeatCount {
                    usleep(useconds_t(intervalMs * 1000))
                }
            }
            return ["ok": true, "result": ["keyCode": keyCodeInt, "mode": mode, "repeat": repeatCount]]

        case "paste_text":
            guard AXIsProcessTrusted() else {
                throw NSError(domain: "SkydiveBridge", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Accessibility permission not granted."
                ])
            }
            guard let text = params["text"] as? String else {
                throw NSError(domain: "SkydiveBridge", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Missing 'text'."
                ])
            }
            let bundleId = (params["bundleId"] as? String) ?? "com.openai.sky.dive"
            let restoreClipboard = (params["restoreClipboard"] as? Bool) ?? true
            let selectAllFirst = (params["selectAllFirst"] as? Bool) ?? false
            let submitReturn = (params["submitReturn"] as? Bool) ?? false
            let mode = (params["mode"] as? String) ?? "hid"

            if mode != "pid", let blockMsg = checkFrontmostSecurityDialog() {
                throw NSError(domain: "SkydiveBridge", code: 423, userInfo: [NSLocalizedDescriptionKey: blockMsg])
            }

            let app = try findRunningApp(bundleId: bundleId)
            if !app.isActive {
                _ = app.activate(options: [.activateAllWindows])
                let waitUntil = Date().addingTimeInterval(1.0)
                while !app.isActive && Date() < waitUntil {
                    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.03))
                }
            }

            let pb = NSPasteboard.general
            var savedItems: [[NSPasteboard.PasteboardType: Data]] = []
            if restoreClipboard, let items = pb.pasteboardItems {
                for item in items {
                    var dict: [NSPasteboard.PasteboardType: Data] = [:]
                    for t in item.types {
                        if let d = item.data(forType: t) {
                            dict[t] = d
                        }
                    }
                    if !dict.isEmpty { savedItems.append(dict) }
                }
            }

            pb.clearContents()
            pb.setString(text, forType: .string)
            usleep(40_000)

            let targetPid: pid_t? = (mode == "pid") ? app.processIdentifier : nil
            if targetPid == nil {
                if let blockMsg = checkFrontmostSecurityDialog() {
                    throw NSError(domain: "SkydiveBridge", code: 423, userInfo: [NSLocalizedDescriptionKey: blockMsg])
                }
            }

            if selectAllFirst {
                try postKeyStroke(keyCode: 0, flags: .maskCommand, targetPid: targetPid) // Cmd+A
                usleep(40_000)
            }
            try postKeyStroke(keyCode: 9, flags: .maskCommand, targetPid: targetPid) // Cmd+V
            usleep(120_000)

            if submitReturn {
                try postKeyStroke(keyCode: 36, flags: [], targetPid: targetPid) // Return
                usleep(60_000)
            }

            if restoreClipboard {
                pb.clearContents()
                if !savedItems.isEmpty {
                    var restored: [NSPasteboardItem] = []
                    for dict in savedItems {
                        let pbi = NSPasteboardItem()
                        for (t, d) in dict {
                            pbi.setData(d, forType: t)
                        }
                        restored.append(pbi)
                    }
                    pb.writeObjects(restored)
                }
            }

            return ["ok": true, "result": ["pastedLength": text.count, "submitted": submitReturn]]

        case "type_text":
            guard AXIsProcessTrusted() else {
                throw NSError(domain: "SkydiveBridge", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Accessibility permission not granted."
                ])
            }
            guard let text = params["text"] as? String else {
                throw NSError(domain: "SkydiveBridge", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Missing 'text'."
                ])
            }
            let bundleId = (params["bundleId"] as? String) ?? "com.openai.sky.dive"
            let mode = (params["mode"] as? String) ?? "hid"
            let submitReturn = (params["submitReturn"] as? Bool) ?? false
            let app = try findRunningApp(bundleId: bundleId)
            let targetPid: pid_t? = (mode == "pid") ? app.processIdentifier : nil
            if targetPid == nil, let blockMsg = checkFrontmostSecurityDialog() {
                throw NSError(domain: "SkydiveBridge", code: 423, userInfo: [NSLocalizedDescriptionKey: blockMsg])
            }

            guard let src = CGEventSource(stateID: .hidSystemState) else {
                throw NSError(domain: "SkydiveBridge", code: 500, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to construct CGEventSource."
                ])
            }
            let utf16 = Array(text.utf16)
            let chunkSize = 16
            var idx = 0
            while idx < utf16.count {
                if targetPid == nil, let blockMsg = checkFrontmostSecurityDialog() {
                    throw NSError(domain: "SkydiveBridge", code: 423, userInfo: [NSLocalizedDescriptionKey: blockMsg])
                }
                let end = min(idx + chunkSize, utf16.count)
                var slice = Array(utf16[idx..<end])
                if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                    down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                    up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                    if let pid = targetPid {
                        down.postToPid(pid)
                        usleep(10_000)
                        up.postToPid(pid)
                    } else {
                        down.post(tap: .cghidEventTap)
                        usleep(10_000)
                        up.post(tap: .cghidEventTap)
                    }
                    usleep(15_000)
                }
                idx = end
            }
            if submitReturn {
                usleep(40_000)
                try postKeyStroke(keyCode: 36, flags: [], targetPid: targetPid)
            }
            return ["ok": true, "result": ["typedLength": text.count, "submitted": submitReturn]]

        case "click_element_center":
            guard AXIsProcessTrusted() else {
                throw NSError(domain: "SkydiveBridge", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Accessibility permission not granted."
                ])
            }
            let bundleId = (params["bundleId"] as? String) ?? "com.openai.sky.dive"
            guard let path = params["path"] as? String else {
                throw NSError(domain: "SkydiveBridge", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Missing 'path'."
                ])
            }
            let offsetX = (params["offsetX"] as? Double) ?? 0.0
            let offsetY = (params["offsetY"] as? Double) ?? 0.0
            let restoreCursor = (params["restoreCursor"] as? Bool) ?? true

            let app = try findRunningApp(bundleId: bundleId)
            let root = AXUIElementCreateApplication(app.processIdentifier)
            let elem = try resolveElementByPath(root: root, path: path)

            guard let posRef = axCopyAttr(elem, "AXPosition"),
                  let sizeRef = axCopyAttr(elem, "AXSize"),
                  CFGetTypeID(posRef) == AXValueGetTypeID(),
                  CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
                throw NSError(domain: "SkydiveBridge", code: 422, userInfo: [
                    NSLocalizedDescriptionKey: "Element at '\(path)' has no AXPosition/AXSize."
                ])
            }
            var pos = CGPoint.zero
            var size = CGSize.zero
            AXValueGetValue(unsafeBitCast(posRef, to: AXValue.self), .cgPoint, &pos)
            AXValueGetValue(unsafeBitCast(sizeRef, to: AXValue.self), .cgSize, &size)

            let targetPoint = CGPoint(x: pos.x + size.width / 2.0 + offsetX, y: pos.y + size.height / 2.0 + offsetY)
            if let blockMsg = checkClickPointBlocked(targetPoint, targetPid: app.processIdentifier) {
                throw NSError(domain: "SkydiveBridge", code: 423, userInfo: [NSLocalizedDescriptionKey: blockMsg])
            }
            let originalMouse = CGEvent(source: nil)?.location

            guard let src = CGEventSource(stateID: .hidSystemState),
                  let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: targetPoint, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: targetPoint, mouseButton: .left) else {
                throw NSError(domain: "SkydiveBridge", code: 500, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to construct mouse CGEvent."
                ])
            }
            down.post(tap: .cghidEventTap)
            usleep(35_000)
            up.post(tap: .cghidEventTap)

            if restoreCursor, let orig = originalMouse {
                usleep(35_000)
                if let moveBack = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: orig, mouseButton: .left) {
                    moveBack.post(tap: .cghidEventTap)
                }
            }
            return ["ok": true, "result": ["clicked": ["x": targetPoint.x, "y": targetPoint.y]]]

        case "quit":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                NSApplication.shared.terminate(nil)
            }
            return ["ok": true, "result": ["quitting": true]]

        default:
            return ["ok": false, "error": ["code": 404, "message": "Unknown method '\(method)'."]]
        }
    } catch let err as NSError {
        return [
            "ok": false,
            "error": [
                "code": err.code,
                "domain": err.domain,
                "message": err.localizedDescription,
            ]
        ]
    }
}

// MARK: - Unix Domain Socket Server

private final class BridgeSocketServer {
    let socketPath: String
    private var listenFd: Int32 = -1

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    func start() throws {
        unlink(socketPath)
        listenFd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFd >= 0 else {
            throw NSError(domain: "SkydiveBridge", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "socket(AF_UNIX) failed: \(String(cString: strerror(errno)))"
            ])
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                for (i, b) in pathBytes.enumerated() { dst[i] = b }
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(listenFd, sa, addrLen)
            }
        }
        guard bindRes == 0 else {
            let e = errno
            close(listenFd)
            throw NSError(domain: "SkydiveBridge", code: Int(e), userInfo: [
                NSLocalizedDescriptionKey: "bind(\(socketPath)) failed: \(String(cString: strerror(e)))"
            ])
        }

        chmod(socketPath, 0o600)

        guard listen(listenFd, 16) == 0 else {
            let e = errno
            close(listenFd)
            throw NSError(domain: "SkydiveBridge", code: Int(e), userInfo: [
                NSLocalizedDescriptionKey: "listen() failed: \(String(cString: strerror(e)))"
            ])
        }

        let fd = listenFd
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                var clientAddr = sockaddr_un()
                var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let clientFd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        accept(fd, sa, &clientLen)
                    }
                }
                if clientFd < 0 {
                    if errno == EINTR { continue }
                    break
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    Self.serveClient(fd: clientFd)
                }
            }
        }
    }

    func cleanup() {
        if listenFd >= 0 {
            close(listenFd)
            listenFd = -1
        }
        unlink(socketPath)
    }

    private static func serveClient(fd: Int32) {
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let newline = UInt8(ascii: "\n")

        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.count > 2_097_152 {
                let errResp = "{\"ok\":false,\"error\":{\"code\":413,\"message\":\"Payload too large\"}}\n"
                _ = errResp.withCString { write(fd, $0, strlen($0)) }
                break
            }
            while let nlIndex = buffer.firstIndex(of: newline) {
                let lineData = buffer.subdata(in: 0..<nlIndex)
                buffer.removeSubrange(0...nlIndex)
                if lineData.isEmpty { continue }

                let responseObj: [String: Any]
                if let jsonObj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                    responseObj = DispatchQueue.main.sync {
                        handleRequest(jsonObj)
                    }
                } else {
                    responseObj = ["ok": false, "error": ["code": 400, "message": "Invalid JSON line"]]
                }

                let safeObj: [String: Any]
                if JSONSerialization.isValidJSONObject(responseObj) {
                    safeObj = responseObj
                } else {
                    safeObj = ["ok": false, "error": ["code": 500, "message": "Non-serializable AX response value"]]
                }

                if var respData = try? JSONSerialization.data(withJSONObject: safeObj, options: []) {
                    respData.append(newline)
                    respData.withUnsafeBytes { rawBuf in
                        if let base = rawBuf.baseAddress {
                            var sent = 0
                            while sent < respData.count {
                                let w = write(fd, base.advanced(by: sent), respData.count - sent)
                                if w <= 0 { break }
                                sent += w
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - App Delegate & Entrypoint

private final class BridgeAppDelegate: NSObject, NSApplicationDelegate {
    let server: BridgeSocketServer

    init(socketPath: String) {
        self.server = BridgeSocketServer(socketPath: socketPath)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try server.start()
        } catch {
            fputs("SkydiveBridge failed to start socket server: \(error.localizedDescription)\n", stderr)
            NSApplication.shared.terminate(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        server.cleanup()
    }
}

let socketPath = resolveSocketPath()
if CommandLine.arguments.contains("--version") {
    print("SkydiveBridge \(kBridgeVersion)")
    exit(0)
}
if CommandLine.arguments.contains("--print-socket-path") {
    print(socketPath)
    exit(0)
}
if isExistingInstanceAlive(socketPath: socketPath) {
    exit(0)
}

private let app = NSApplication.shared
app.setActivationPolicy(.accessory)
private let delegate = BridgeAppDelegate(socketPath: socketPath)
app.delegate = delegate
app.run()
