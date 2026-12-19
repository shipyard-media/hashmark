import UIKit
import WebKit
import os

/// UI tests only (with MainThreadWatchdog): every 5 seconds, logs which layers in the app's windows
/// have animations running (class, keys, duration, repeat count), at public privacy. XCTest waits
/// for the app's animations to finish before each tap; when it times out ("App animations
/// complete notification not received"), this says what was still animating.
enum AnimationProbe {
    private static let log = Logger(subsystem: "com.toddw.Hashmark", category: "animations")
    private static var timer: Timer?
    /// The preview, whose loading state is logged with the animations.
    static weak var webView: WKWebView?

    static func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in report() }
    }

    private static func report() {
        if let web = webView {
            log.notice("PREVIEW isLoading \(web.isLoading, privacy: .public), progress \(web.estimatedProgress, privacy: .public), hidden \(web.isHidden, privacy: .public), find navigator \(web.findInteraction?.isFindNavigatorVisible ?? false, privacy: .public)")
        }
        var found: [String] = []
        var windows = 0
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                windows += 1
                let root = window.rootViewController.map { String(describing: type(of: $0)) } ?? "no root"
                collect(window.layer, owner: "\(type(of: window)) level \(window.windowLevel.rawValue) root \(root)", into: &found)
            }
        }
        guard !found.isEmpty else { return }
        log.notice("ANIMATING \(found.count, privacy: .public) layers in \(windows, privacy: .public) windows: \(found.prefix(12).joined(separator: " | "), privacy: .public)")
    }

    private static func collect(_ layer: CALayer, owner: String, into found: inout [String]) {
        if let keys = layer.animationKeys(), !keys.isEmpty {
            let details = keys.compactMap { key -> String? in
                guard let animation = layer.animation(forKey: key) else { return nil }
                let repeats = animation.repeatCount == .infinity ? "forever" : String(animation.repeatCount)
                return "\(key)(\(type(of: animation)), \(animation.duration) s, repeat \(repeats))"
            }
            var name = layer.delegate.map { String(describing: type(of: $0)) } ?? String(describing: type(of: layer))
            // Where it sits: the views above it, nearest first.
            var chain: [String] = []
            var view = (layer.delegate as? UIView)?.superview
            while let v = view, chain.count < 5 { chain.append(String(describing: type(of: v))); view = v.superview }
            if !chain.isEmpty { name += " in " + chain.joined(separator: " < ") }
            found.append("\(owner)>\(name): \(details.joined(separator: ", "))")
        }
        for sub in layer.sublayers ?? [] { collect(sub, owner: owner, into: &found) }
    }
}

/// UI tests only: notes each change to the bar's items, title and More menu, with the time, so a
/// bar that is changed around the first tap on More shows in the simulator's log.
enum BarLog {
    private static let log = Logger(subsystem: "com.toddw.Hashmark", category: "bars")
    static func note(_ message: String) {
        guard MainThreadWatchdog.isUITest else { return }
        log.notice("BAR \(message, privacy: .public)")
    }
}
