import AppKit
import SwiftUI

/// Wraps a SwiftUI hosting view inside a plain container `NSView` so it is never assigned directly
/// as an `NSPanel`'s `contentView`.
///
/// On macOS 27+, `NSHostingView.windowDidLayout()` still invokes `updateAnimatedWindowSize(_:)`
/// when the hosting view is directly the window's `contentView`, even with `sizingOptions = []`.
/// Resizing the window from inside `NSWindow.layoutIfNeeded()` invalidates `safeAreaInsets` and
/// re-posts `_postWindowNeedsUpdateConstraints` within the same display cycle, which can loop
/// until AppKit aborts with `NSGenericException`.
@MainActor
final class PanelHostingContainerView: NSView {
    let hostedView: NSView

    init(hostedView: NSView, frame: NSRect = .zero) {
        self.hostedView = hostedView
        super.init(frame: frame)
        hostedView.translatesAutoresizingMaskIntoConstraints = true
        hostedView.autoresizingMask = [.width, .height]
        hostedView.frame = bounds
        addSubview(hostedView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Plain container `NSViewController` that embeds an `NSHostingController` as a child so its
/// `NSHostingView` is not directly the window's `contentView`.
@MainActor
final class PanelHostingContainerViewController<Content: View>: NSViewController {
    let hostingController: NSHostingController<Content>
    private let initialSize: NSSize

    init(hostingController: NSHostingController<Content>, initialSize: NSSize) {
        self.hostingController = hostingController
        self.initialSize = initialSize
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        hostingController.sizingOptions = []
        addChild(hostingController)
        view = PanelHostingContainerView(
            hostedView: hostingController.view,
            frame: NSRect(origin: .zero, size: initialSize)
        )
    }
}

extension NSPanel {
    /// Installs an `NSHostingView` inside a `PanelHostingContainerView` with automatic window
    /// sizing disabled.
    @MainActor
    func setHostedContent<Content: View>(
        _ hostingView: NSHostingView<Content>,
        clearLayerBackground: Bool = false
    ) {
        hostingView.sizingOptions = []
        if clearLayerBackground {
            hostingView.wantsLayer = true
            hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        }
        let container = PanelHostingContainerView(
            hostedView: hostingView,
            frame: NSRect(origin: .zero, size: contentLayoutRect.size)
        )
        if clearLayerBackground {
            container.wantsLayer = true
            container.layer?.backgroundColor = NSColor.clear.cgColor
        }
        contentView = container
    }

    /// Installs an `NSHostingController` inside a container view/controller so its `NSHostingView`
    /// is never directly the panel's `contentView`.
    @MainActor
    func setHostedContent<Content: View>(
        controller hostingController: NSHostingController<Content>,
        asContentViewController: Bool = false
    ) {
        hostingController.sizingOptions = []
        if asContentViewController {
            contentViewController = PanelHostingContainerViewController(
                hostingController: hostingController,
                initialSize: contentLayoutRect.size
            )
        } else {
            contentView = PanelHostingContainerView(
                hostedView: hostingController.view,
                frame: NSRect(origin: .zero, size: contentLayoutRect.size)
            )
        }
    }
}
