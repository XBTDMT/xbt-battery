import AppKit
import SwiftUI

/// QA round 1, wave D, pick 6A (ruled by the owner 2026-12-24, "Build all my picks"; knowledge/35-qa-visual-options.html
/// section 6): the enclosing scroll view always uses OVERLAY scrollers, so the bar floats over the edge and the
/// column never narrows or shifts when the page becomes scrollable. With a mouse attached (or "Show scroll bars:
/// Always") macOS picks the legacy style, whose gutter took ≈ 17 pt from the page.
///
/// Placed as a zero-size `.background` inside a SwiftUI `ScrollView`'s content: the view finds its enclosing
/// `NSScrollView` once it is in a window, sets the style, and sets it again whenever the system preference changes
/// (AppKit re-applies the preferred style to every scroll view on that change).
struct DSOverlayScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> OverlayScrollerProbe { OverlayScrollerProbe() }
    func updateNSView(_ nsView: OverlayScrollerProbe, context: Context) { nsView.apply() }

    final class OverlayScrollerProbe: NSView {
        nonisolated(unsafe) private var observer: NSObjectProtocol?   // written on main only; read once in deinit
        /// SwiftUI re-applies the system's preferred style when the scroll view's indicators change (measured in the
        /// render harness: overlay at first, legacy once the page became scrollable), so the style is watched.
        private var styleWatch: NSKeyValueObservation?
        private weak var watched: NSScrollView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            guard observer == nil, window != nil else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                // After AppKit's own handler has reset the style.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply() } }
            }
        }

        override func layout() {
            super.layout()
            apply()
        }

        func apply() {
            guard let scroll = enclosingScrollView else { return }
            if watched !== scroll {
                watched = scroll
                styleWatch = scroll.observe(\.scrollerStyle, options: [.new]) { scroll, _ in
                    MainActor.assumeIsolated {
                        if scroll.scrollerStyle != .overlay { scroll.scrollerStyle = .overlay }
                    }
                }
            }
            if scroll.scrollerStyle != .overlay { scroll.scrollerStyle = .overlay }
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
