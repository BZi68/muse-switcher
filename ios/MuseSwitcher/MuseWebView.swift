import SwiftUI
import UIKit
import WebKit

/// SwiftUI wrapper around a WKWebView owned by WebViewManager.
/// The web view itself is kept alive by the manager, so switching accounts
/// never reloads the page.
struct MuseWebView: UIViewRepresentable {
    let webView: WKWebView

    /// muse.ai page background: near-black in dark mode, white in
    /// light. Painted behind/around the web view so the home-indicator
    /// strip and any overscroll area blend with the page instead of
    /// showing the window's pure black.
    static let pageBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.09, green: 0.09, blue: 0.09, alpha: 1)
            : .white
    }

    func makeUIView(context: Context) -> WKWebView {
        applyBackground(webView)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // The manager owns the web view and its state; only the
        // background is re-asserted (cheap, idempotent).
        applyBackground(uiView)
    }

    private func applyBackground(_ webView: WKWebView) {
        webView.isOpaque = true
        webView.backgroundColor = Self.pageBackground
        webView.scrollView.backgroundColor = Self.pageBackground
        if #available(iOS 15.0, *) {
            webView.underPageBackgroundColor = Self.pageBackground
        }
    }
}
