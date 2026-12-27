import Foundation
import UIKit
import MessageWidget
import WidgetCoreValues

/// One Telegram widget at a fixed size: the Apps tab's `renderer: telegram` tile (docs/relay-telegram-widgets.md, §4).
/// The document is laid out at the view's width and clipped at its height (the runtime's `maximumHeight`); the view is
/// transparent, so the tile's glass shows through. Main thread.
public final class RelayTGWidgetTile: UIView {
    public let source: String
    public let bridge: RelayTGWidgetBridge
    public let storageKey: RelayTGWidgetStorage.Key?
    public private(set) var instance: MessageWidgetInstance?
    /// Why the widget is not running: it failed to start, or stopped (the runtime's reason).
    public var problem: String? {
        guard let instance = self.instance else {
            return "not started"
        }
        if instance.failedToStart {
            return "failed to start" + (instance.lastError.map { ": " + $0 } ?? "")
        }
        return instance.deadReason
    }
    /// Milliseconds from creation to the first reported height, for the comparison with web widgets.
    public private(set) var firstReportMs: Double?
    private let created = CACurrentMediaTime()
    /// The boot sentinel's key (§3.6): recorded before the boot, cleared by the first report.
    private let sentinelKey: String?
    private var visible = false
    private var laidOutWidth: CGFloat = 0.0

    /// Nil when the sentinel turned this widget off (`sentinelKey`), or the runtime made no widget.
    public init?(source: String, palette: RelayTGWidgetPalette, state: MessageWidgetState, context: MessageWidgetContext, target: RelayTGWidgetTarget, host: RelayTGWidgetHosting?, storageKey: RelayTGWidgetStorage.Key?, sentinelKey: String? = nil) {
        RelayTGWidgets.bootstrap()
        if let sentinelKey, RelayTGWidgetSentinel.shared.isDisabled(key: sentinelKey) {
            return nil
        }
        self.source = source
        self.bridge = RelayTGWidgetBridge(target: target, host: host)
        self.storageKey = storageKey
        self.sentinelKey = sentinelKey
        let storage = storageKey.map { RelayTGWidgetStorage.shared.preload($0) } ?? .empty
        if let sentinelKey {
            RelayTGWidgetSentinel.shared.willBoot(key: sentinelKey)
        }
        guard let instance = MessageWidgetInstance(source: source, theme: palette.theme, stoppedLabel: RelayTGWidgets.stoppedLabel, maxMessageLength: RelayTGWidgets.maxMessageLength, locale: RelayTGWidgets.locale, storage: storage, context: context, state: state) else {
            if let sentinelKey {
                RelayTGWidgetSentinel.shared.didReport(key: sentinelKey)
            }
            return nil
        }
        self.instance = instance
        super.init(frame: .zero)
        self.backgroundColor = .clear
        self.clipsToBounds = true
        instance.onLayoutChange = { [weak self] in
            guard let self, let instance = self.instance else {
                return
            }
            if self.firstReportMs == nil, instance.reportedHeight != nil {
                self.firstReportMs = (CACurrentMediaTime() - self.created) * 1000.0
                self.noteReported()
            }
            self.setNeedsLayout()
        }
        instance.onBridge = { [weak self] call in
            guard let self, let instance = self.instance else {
                return
            }
            self.bridge.handle(call, instance: instance)
        }
        if let storageKey {
            instance.onStorageCommit = { commit in
                RelayTGWidgetStorage.shared.commit(storageKey, commit)
            }
        }
        self.addSubview(instance.view)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        let instance = self.instance
        let storageKey = self.storageKey
        let teardown = {
            instance?.destroy()
            if let storageKey {
                RelayTGWidgetStorage.shared.flush(storageKey)
            }
        }
        if Thread.isMainThread {
            teardown()
        } else {
            DispatchQueue.main.async(execute: teardown)
        }
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        guard let instance = self.instance, self.bounds.width > 1.0 else {
            return
        }
        instance.maximumHeight = max(50.0, self.bounds.height)
        if abs(self.laidOutWidth - self.bounds.width) > 0.5 || instance.reportedHeight == nil {
            self.laidOutWidth = self.bounds.width
        }
        let size = instance.layout(width: self.bounds.width)
        // The boot usually finishes inside layout's wait, which reports no change: the first height counts here too.
        if self.firstReportMs == nil, instance.reportedHeight != nil {
            self.firstReportMs = (CACurrentMediaTime() - self.created) * 1000.0
        }
        if instance.reportedHeight != nil || instance.failedToStart {
            self.noteReported()
        }
        instance.view.frame = CGRect(x: 0.0, y: 0.0, width: self.bounds.width, height: min(max(size.height, 1.0), self.bounds.height))
    }

    private var reportedToSentinel = false

    private func noteReported() {
        guard !self.reportedToSentinel, let sentinelKey = self.sentinelKey else {
            return
        }
        self.reportedToSentinel = true
        RelayTGWidgetSentinel.shared.didReport(key: sentinelKey)
    }

    /// On screen and in a live tab: frames and timers run; otherwise 1 Hz timers, no frames (the runtime's pause).
    public func setVisible(_ visible: Bool) {
        guard self.visible != visible else {
            return
        }
        self.visible = visible
        self.instance?.setVisible(visible)
        if !visible, let storageKey = self.storageKey {
            RelayTGWidgetStorage.shared.flush(storageKey)
        }
    }

    public func setState(_ state: MessageWidgetState) {
        self.instance?.setState(state)
    }

    public func setPalette(_ palette: RelayTGWidgetPalette) {
        self.instance?.setTheme(palette.theme)
    }

    /// The widget's picture at the view's size (the morph's picture and the tab's snapshot).
    public func snapshotImage(scale: CGFloat) -> UIImage? {
        guard let instance = self.instance, self.bounds.width > 0.0, self.bounds.height > 0.0 else {
            return nil
        }
        guard let image = instance.documentImage(rect: CGRect(origin: .zero, size: self.bounds.size), scale: scale) else {
            return nil
        }
        return UIImage(cgImage: image, scale: scale, orientation: .up)
    }
}
