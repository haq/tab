import AppKit
import QuartzCore

/// Lightweight, manual-layout row view with zero Auto Layout overhead.
/// Pre-allocated in a pool at startup so opening the switcher requires zero allocations.
private final class SwitcherRowView: NSView {
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let appNameField = NSTextField(labelWithString: "")
    private let badgeField = NSTextField(labelWithString: "")
    private let badgeLayer = CALayer()

    private static let titleFont = NSFont.systemFont(ofSize: 13.5, weight: .medium)
    private static let appFont = NSFont.systemFont(ofSize: 12.0, weight: .regular)
    private static let badgeFont = NSFont.monospacedSystemFont(ofSize: 10.0, weight: .semibold)

    private static let primaryTextColor = NSColor(white: 0.96, alpha: 1.0)
    private static let dimmedTextColor = NSColor(white: 0.72, alpha: 0.85)
    private static let secondaryTextColor = NSColor(white: 0.62, alpha: 0.92)
    private static let selectedSecondaryColor = NSColor(white: 0.85, alpha: 0.95)
    private static let badgeBgColor = NSColor(white: 1.0, alpha: 0.11).cgColor
    private static let badgeTextColor = NSColor(white: 0.82, alpha: 0.95)

    private var hasBadge = false
    private var isDimmed = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        addSubview(iconView)

        titleField.font = Self.titleFont
        titleField.textColor = Self.primaryTextColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.cell?.truncatesLastVisibleLine = true
        titleField.isBezeled = false
        titleField.drawsBackground = false
        titleField.isEditable = false
        titleField.isSelectable = false
        addSubview(titleField)

        appNameField.font = Self.appFont
        appNameField.textColor = Self.secondaryTextColor
        appNameField.alignment = .right
        appNameField.lineBreakMode = .byTruncatingTail
        appNameField.maximumNumberOfLines = 1
        appNameField.isBezeled = false
        appNameField.drawsBackground = false
        appNameField.isEditable = false
        appNameField.isSelectable = false
        addSubview(appNameField)

        badgeLayer.backgroundColor = Self.badgeBgColor
        badgeLayer.cornerRadius = 4
        layer?.addSublayer(badgeLayer)

        badgeField.font = Self.badgeFont
        badgeField.textColor = Self.badgeTextColor
        badgeField.alignment = .center
        badgeField.isBezeled = false
        badgeField.drawsBackground = false
        badgeField.isEditable = false
        badgeField.isSelectable = false
        addSubview(badgeField)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func configure(with item: WindowRowSnapshot, width: CGFloat, height: CGFloat) {
        self.frame = NSRect(x: 0, y: 0, width: width, height: height)

        iconView.image = item.icon
        isDimmed = item.isMinimized || item.isHidden
        iconView.alphaValue = isDimmed ? 0.5 : 1.0

        titleField.stringValue = item.title
        titleField.textColor = isDimmed ? Self.dimmedTextColor : Self.primaryTextColor

        // Avoid redundant "Safari — Safari" if title == appName
        let showAppName = item.title != item.appName
        appNameField.stringValue = showAppName ? item.appName : ""

        // Build compact status badge for cross-Space / fullscreen / minimized / hidden windows
        var badgeText = ""
        if item.isMinimized {
            badgeText = "MIN"
        } else if item.isHidden {
            badgeText = "HID"
        } else if !item.isOnCurrentSpace {
            if item.isFullscreenSpace {
                badgeText = "FS"
            } else if let spaceIdx = item.spaceIndex {
                badgeText = "S\(spaceIdx)"
            }
        }

        hasBadge = !badgeText.isEmpty
        badgeField.stringValue = badgeText
        badgeField.isHidden = !hasBadge
        badgeLayer.isHidden = !hasBadge

        layoutManually(width: width, height: height, showAppName: showAppName)
    }

    func setSelected(_ selected: Bool) {
        if selected {
            titleField.textColor = NSColor.white
            appNameField.textColor = Self.selectedSecondaryColor
        } else {
            titleField.textColor = isDimmed ? Self.dimmedTextColor : Self.primaryTextColor
            appNameField.textColor = Self.secondaryTextColor
        }
    }

    private func layoutManually(width: CGFloat, height: CGFloat, showAppName: Bool) {
        let leftPad: CGFloat = 10
        let rightPad: CGFloat = 10
        let iconSize: CGFloat = 22
        let iconY = floor((height - iconSize) * 0.5)
        iconView.frame = NSRect(x: leftPad, y: iconY, width: iconSize, height: iconSize)

        var rightCursor = width - rightPad

        if hasBadge {
            let badgeW: CGFloat = 30
            let badgeH: CGFloat = 17
            let badgeY = floor((height - badgeH) * 0.5)
            rightCursor -= badgeW
            badgeLayer.frame = NSRect(x: rightCursor, y: badgeY, width: badgeW, height: badgeH)
            badgeField.frame = NSRect(x: rightCursor, y: badgeY + 1.5, width: badgeW, height: badgeH - 2)
            rightCursor -= 8
        }

        if showAppName {
            let maxAppW: CGFloat = 135
            let measured = min(appNameField.attributedStringValue.size().width + 4, maxAppW)
            let appH: CGFloat = 16
            let appY = floor((height - appH) * 0.5)
            rightCursor -= measured
            appNameField.frame = NSRect(x: rightCursor, y: appY, width: measured, height: appH)
            rightCursor -= 10
        } else {
            appNameField.frame = .zero
        }

        let titleX = leftPad + iconSize + 10
        let titleW = max(40, rightCursor - titleX)
        let titleH: CGFloat = 18
        let titleY = floor((height - titleH) * 0.5)
        titleField.frame = NSRect(x: titleX, y: titleY, width: titleW, height: titleH)
    }
}

/// Flipped container holding pooled rows + a single O(1) GPU selection highlight layer.
private final class SwitcherListContainer: NSView {
    override var isFlipped: Bool { true }
}

/// Pre-warmed, borderless, zero-animation floating panel designed for < 1ms display.
final class SwitcherPanel: NSPanel {
    private let panelWidth: CGFloat = 560
    private let rowHeight: CGFloat = 38
    private let outerPadding: CGFloat = 8
    private let maxVisibleRows: Int = 14

    private let effectView = NSVisualEffectView()
    private let scrollView = NSScrollView()
    private let listContainer = SwitcherListContainer()
    private let selectionLayer = CALayer()

    private var rowPool: [SwitcherRowView] = []
    private var visibleCount: Int = 0
    private var currentSelectedIndex: Int = -1
    private var trackingArea: NSTrackingArea?
    private var lastMousePoint: NSPoint = .zero
    private var hasReceivedInitialMouseMove = false

    var onRowHover: ((Int) -> Void)?
    var onRowClick: ((Int) -> Void)?

    init() {
        let initialRect = NSRect(x: 0, y: 0, width: 560, height: 120)
        super.init(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = false
        // Float above everything including fullscreen apps, Dock, and menu bar
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .stationary,
        ]

        setupViews()
        prewarmPool(count: 24)
    }

    private func setupViews() {
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.appearance = NSAppearance(named: .darkAqua)
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 14
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1.0
        effectView.layer?.borderColor = NSColor(white: 1.0, alpha: 0.14).cgColor

        contentView = effectView

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = listContainer
        effectView.addSubview(scrollView)

        listContainer.wantsLayer = true

        // Single GPU-backed selection highlight layer: moving selection is a single frame set!
        selectionLayer.backgroundColor = NSColor(calibratedRed: 0.24, green: 0.52, blue: 0.96, alpha: 0.38).cgColor
        selectionLayer.borderColor = NSColor(calibratedRed: 0.45, green: 0.70, blue: 1.0, alpha: 0.55).cgColor
        selectionLayer.borderWidth = 1.0
        selectionLayer.cornerRadius = 8
        selectionLayer.zPosition = -1
        listContainer.layer?.addSublayer(selectionLayer)
    }

    private func prewarmPool(count: Int) {
        rowPool.reserveCapacity(count)
        let rowWidth = panelWidth - outerPadding * 2
        for _ in 0..<count {
            let row = SwitcherRowView(frame: NSRect(x: 0, y: 0, width: rowWidth, height: rowHeight))
            row.isHidden = true
            listContainer.addSubview(row)
            rowPool.append(row)
        }
    }

    private func ensurePoolSize(_ needed: Int) {
        guard needed > rowPool.count else { return }
        let rowWidth = panelWidth - outerPadding * 2
        for _ in rowPool.count..<needed {
            let row = SwitcherRowView(frame: NSRect(x: 0, y: 0, width: rowWidth, height: rowHeight))
            row.isHidden = true
            listContainer.addSubview(row)
            rowPool.append(row)
        }
    }

    /// Renders `items` and immediately shows the panel centered on the active screen with zero animation.
    func show(items: [WindowRowSnapshot], selectedIndex: Int) {
        guard !items.isEmpty else {
            hideInstant()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        ensurePoolSize(items.count)
        visibleCount = items.count
        hasReceivedInitialMouseMove = false
        lastMousePoint = NSEvent.mouseLocation

        let clampedRows = min(items.count, maxVisibleRows)
        let contentHeight = CGFloat(items.count) * rowHeight
        let visibleListHeight = CGFloat(clampedRows) * rowHeight
        let totalHeight = visibleListHeight + outerPadding * 2

        // Position centered on the screen containing the mouse cursor (matches multi-monitor expectation)
        let screen = activeScreen()
        let screenFrame = screen.visibleFrame
        let finalWidth = min(panelWidth, screenFrame.width - 40)
        let x = floor(screenFrame.midX - finalWidth * 0.5)
        let y = floor(screenFrame.midY - totalHeight * 0.5)

        let rowWidth = finalWidth - outerPadding * 2
        setFrame(NSRect(x: x, y: y, width: finalWidth, height: totalHeight), display: false)
        effectView.frame = NSRect(x: 0, y: 0, width: finalWidth, height: totalHeight)
        scrollView.frame = NSRect(x: outerPadding, y: outerPadding, width: rowWidth, height: visibleListHeight)
        listContainer.frame = NSRect(x: 0, y: 0, width: rowWidth, height: contentHeight)

        for i in 0..<items.count {
            let row = rowPool[i]
            row.configure(with: items[i], width: rowWidth, height: rowHeight)
            row.frame.origin = NSPoint(x: 0, y: CGFloat(i) * rowHeight)
            row.setSelected(i == selectedIndex)
            row.isHidden = false
        }

        if items.count < rowPool.count {
            for i in items.count..<rowPool.count {
                if !rowPool[i].isHidden {
                    rowPool[i].isHidden = true
                }
            }
        }

        currentSelectedIndex = selectedIndex
        updateSelectionLayer(index: selectedIndex, width: rowWidth, scrollToVisible: true)
        installTrackingArea()

        CATransaction.commit()

        orderFrontRegardless()
        // Re-assert top window server ordering instantly
        SkyLightBridge.orderWindowAboveAll(CGWindowID(windowNumber))
    }

    /// O(1) selection update when pressing Tab/Shift+Tab/Arrows while open (~20 microseconds).
    func updateSelection(to newIndex: Int) {
        guard newIndex >= 0 && newIndex < visibleCount else { return }
        guard newIndex != currentSelectedIndex else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if currentSelectedIndex >= 0 && currentSelectedIndex < visibleCount {
            rowPool[currentSelectedIndex].setSelected(false)
        }
        rowPool[newIndex].setSelected(true)
        currentSelectedIndex = newIndex

        let rowWidth = scrollView.frame.width
        updateSelectionLayer(index: newIndex, width: rowWidth, scrollToVisible: true)

        CATransaction.commit()
    }

    func hideInstant() {
        guard isVisible else { return }
        orderOut(nil)
    }

    private func updateSelectionLayer(index: Int, width: CGFloat, scrollToVisible: Bool) {
        let y = CGFloat(index) * rowHeight
        let targetRect = NSRect(x: 0, y: y, width: width, height: rowHeight)
        selectionLayer.frame = targetRect

        if scrollToVisible && visibleCount > maxVisibleRows {
            let clipBounds = scrollView.contentView.bounds
            if targetRect.minY < clipBounds.minY {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetRect.minY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            } else if targetRect.maxY > clipBounds.maxY {
                let newY = targetRect.maxY - clipBounds.height
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, newY)))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        } else if visibleCount <= maxVisibleRows {
            scrollView.contentView.scroll(to: .zero)
        }
    }

    private func activeScreen() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        for screen in NSScreen.screens where NSMouseInRect(mouse, screen.frame, false) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }

    // MARK: - Mouse Hover & Click Support

    private func installTrackingArea() {
        if let existing = trackingArea {
            listContainer.removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: listContainer.bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        listContainer.addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let screenPoint = NSEvent.mouseLocation
        if !hasReceivedInitialMouseMove {
            let dx = abs(screenPoint.x - lastMousePoint.x)
            let dy = abs(screenPoint.y - lastMousePoint.y)
            if dx < 4 && dy < 4 { return }
            hasReceivedInitialMouseMove = true
        }
        lastMousePoint = screenPoint

        let pt = listContainer.convert(event.locationInWindow, from: nil)
        let idx = Int(floor(pt.y / rowHeight))
        if idx >= 0 && idx < visibleCount && idx != currentSelectedIndex {
            onRowHover?(idx)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = listContainer.convert(event.locationInWindow, from: nil)
        let idx = Int(floor(pt.y / rowHeight))
        if idx >= 0 && idx < visibleCount {
            onRowClick?(idx)
        }
    }
}
