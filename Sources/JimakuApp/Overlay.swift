import AppKit
import Foundation
import JimakuCore
import QuartzCore

@MainActor
final class CaptionOverlay {
    private static let maxHistoryCount = 2
    private static let expiryDuration: TimeInterval = 14.0
    private static let expiryFadeWindow: TimeInterval = 2.0
    private static let editBarHeight: CGFloat = 32
    private static let resizeHandleWidth: CGFloat = 14
    private static let horizontalInset: CGFloat = 24
    private static let verticalPadding: CGFloat = 14
    private static let entrySpacing: CGFloat = 10
    private static let lineSpacing: CGFloat = 4

    private struct CaptionEntry {
        let block: Int
        let speakerSpan: Range<Double>?
        var revision: Int
        var stage: CaptionStage
        var source: String
        let sourceLanguage: CaptionLanguage?
        let expectsTranslation: Bool
        var translation: String?
        var translationIsStale: Bool
        var updatedAt: Date

        func hasSameContent(as other: CaptionEntry) -> Bool {
            stage == other.stage && speakerSpan == other.speakerSpan
                && source == other.source && expectsTranslation == other.expectsTranslation
                && translation == other.translation && translationIsStale == other.translationIsStale
        }
    }

    private enum SlotRole {
        case active
        case recentHistory
        case olderHistory
    }

    private typealias CaptionRow = (entry: CaptionEntry, role: SlotRole)

    private struct RenderedRow {
        let stage: CaptionStage
        let primary: String
        let original: String
        let minY: CGFloat
    }

    private let settingsURL: URL
    private var settings: OverlaySettings
    private let expectsTranslation: Bool
    private let onQuit: (@MainActor () -> Void)?

    private let panel: OverlayPanel
    private let background: NSVisualEffectView
    private let scrimView: NSView
    private let dragSurface: OverlayDragSurface
    private let editBar: OverlayEditBar
    private let leftHandle: OverlayResizeHandle
    private let rightHandle: OverlayResizeHandle
    private let slots: [CaptionSlotView]
    private let dividers: [NSView]
    private let statusLabel: NSTextField

    private var statusItem: NSStatusItem?
    private let menuController: OverlayMenuController
    private var screenObserver: NSObjectProtocol?
    private var expiryTimer: Timer?

    private var history: [CaptionEntry] = []
    private var activeEntry: CaptionEntry?
    private var presentedEntries: [CaptionRow] = []
    private var speakerTimeline: LiveSpeakerTimeline?
    private var revisionWindow = CaptionRevisionWindow()
    private var presentationTask: Task<Void, Never>?
    private var statusText: String?
    private var isEditMode = false
    private var didModifyInEditMode = false
    private var isClosed = false

    private var preferredScreenKey: String?
    private var activeScreenKey: String?

    init(
        stateDirectory: URL? = nil,
        expectsTranslation: Bool = true,
        showsSpeakers: Bool = false,
        onQuit: (@MainActor () -> Void)? = nil
    ) {
        self.settingsURL = OverlaySettings.resolveFileURL(stateDirectory: stateDirectory)
        self.settings = OverlaySettings.load(from: settingsURL)
        self.expectsTranslation = expectsTranslation
        self.speakerTimeline = showsSpeakers ? LiveSpeakerTimeline() : nil
        self.onQuit = onQuit
        self.preferredScreenKey = settings.lastScreenKey

        let darkAppearance = NSAppearance(named: .darkAqua)

        panel = OverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 96),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = darkAppearance
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        background = NSVisualEffectView()
        background.appearance = darkAppearance
        background.material = .hudWindow
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.masksToBounds = true
        background.layer?.borderWidth = 1
        background.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        panel.contentView = background

        scrimView = NSView()
        scrimView.wantsLayer = true
        scrimView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.22).cgColor
        scrimView.autoresizingMask = [.width, .height]
        background.addSubview(scrimView)

        slots = (0..<3).map { _ in CaptionSlotView() }
        for slot in slots {
            background.addSubview(slot)
        }

        dividers = (0..<2).map { _ in
            let line = NSView()
            line.wantsLayer = true
            line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
            line.isHidden = true
            return line
        }
        for divider in dividers {
            background.addSubview(divider)
        }

        statusLabel = Self.makeLabel()
        statusLabel.isHidden = true
        background.addSubview(statusLabel)

        dragSurface = OverlayDragSurface()
        dragSurface.autoresizingMask = [.width, .height]
        dragSurface.isHidden = true
        background.addSubview(dragSurface)

        editBar = OverlayEditBar()
        editBar.isHidden = true
        background.addSubview(editBar)

        leftHandle = OverlayResizeHandle(edge: .left)
        leftHandle.isHidden = true
        background.addSubview(leftHandle)

        rightHandle = OverlayResizeHandle(edge: .right)
        rightHandle.isHidden = true
        background.addSubview(rightHandle)

        menuController = OverlayMenuController()

        wireInteractions()
        setupStatusItem()
        observeScreenChanges()
        applyInitialPlacement()
    }

    func status(_ text: String) {
        guard !isClosed else { return }
        statusText = text
        renderAndLayout(showPanel: true)
    }

    func updateSpeakers(_ update: LiveSpeakerUpdate) {
        guard !isClosed, speakerTimeline != nil else { return }
        speakerTimeline?.accept(update)
        // Label the rows actually on screen, including history. A late
        // result must never reopen a row, refresh its age, or replay text.
        for (slot, row) in zip(slots, presentedEntries) {
            slot.setSpeaker(speakerLabel(for: row.entry))
        }
    }

    private func speakerLabel(for entry: CaptionEntry) -> LiveSpeakerLabel? {
        guard let span = entry.speakerSpan, !entry.translationIsStale else { return nil }
        return speakerTimeline?.label(for: span, draft: entry.stage == .draft)
    }

    func update(_ caption: Caption, expectsTranslation: Bool) {
        guard !isClosed else { return }
        let trimmedSource = caption.displaySource.trimmingCharacters(in: .whitespacesAndNewlines)
        let incomingTranslation = caption.translation
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let now = Date()

        if trimmedSource.isEmpty {
            let clearsActive = activeEntry?.block == caption.block && caption.stage == .final
            if clearsActive {
                activeEntry = nil
            }
            if activeEntry == nil && history.isEmpty && statusText == nil {
                statusText = "再生音声を待っています"
            }
            if clearsActive {
                presentCaptions(visibleEntries(), animate: false)
            } else {
                renderAndLayout(showPanel: true)
            }
            updateExpiryTimer()
            return
        }

        let previous = visibleEntries()
        statusText = nil
        ingest(CaptionEntry(
            block: caption.block, speakerSpan: speakerTimeline == nil ? nil : caption.speakerSpan,
            revision: caption.revision, stage: caption.stage, source: trimmedSource,
            sourceLanguage: caption.sourceLanguage, expectsTranslation: expectsTranslation,
            translation: incomingTranslation, translationIsStale: false, updatedAt: now
        ))
        pruneExpired(now: now)
        let entries = visibleEntries()
        let rowsChanged = entries.map(\.entry.block) != presentedEntries.map(\.entry.block)
        let finalized = zip(presentedEntries, entries).contains {
            $0.entry.stage == .draft && $1.entry.stage == .final
        }
        if rowsChanged || finalized || isEditMode {
            presentCaptions(entries)
        } else if zip(previous, entries).contains(where: { !$0.entry.hasSameContent(as: $1.entry) }) {
            deferPresentation()
        }
        updateExpiryTimer()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true

        cancelPresentation()
        expiryTimer?.invalidate()
        expiryTimer = nil

        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
            screenObserver = nil
        }

        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }

        panel.allowsKeyFocus = false
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
    }

    // MARK: - Caption State & Presentation

    private func deferPresentation() {
        let now = ContinuousClock.now
        let previousDeadline = revisionWindow.deadline
        let deadline = revisionWindow.deferRevision(at: now)
        if deadline <= now {
            presentCaptions(visibleEntries())
            return
        }
        guard deadline != previousDeadline else { return }
        presentationTask?.cancel()
        presentationTask = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline, tolerance: .zero)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            // Resolve the visible rows at display time so a deferred update cannot replay an old revision.
            self.presentCaptions(self.visibleEntries())
        }
    }

    private func cancelPresentation() {
        presentationTask?.cancel()
        presentationTask = nil
        revisionWindow.reset()
    }

    private func presentCaptions(_ entries: [CaptionRow], animate: Bool = true) {
        cancelPresentation()
        let previous = presentedEntries
        presentedEntries = entries
        renderAndLayout(showPanel: true, previousEntries: animate ? previous : [])
    }

    private func ingest(_ incoming: CaptionEntry) {
        if var active = activeEntry {
            if incoming.block == active.block {
                applyUpdate(&active, with: incoming)
                activeEntry = active
                return
            }

            if incoming.block < active.block {
                if let index = history.firstIndex(where: { $0.block == incoming.block }) {
                    var existing = history[index]
                    applyUpdate(&existing, with: incoming)
                    history[index] = existing
                } else if incoming.stage == .final {
                    insertIntoHistory(incoming)
                }
                return
            }

            // block > active.block: promote finalized active entry into history.
            if active.stage == .final {
                insertIntoHistory(active)
            }
        }
        activeEntry = incoming
    }

    private func applyUpdate(_ entry: inout CaptionEntry, with incoming: CaptionEntry) {
        let sameLanguage = entry.sourceLanguage == incoming.sourceLanguage
        if incoming.revision < entry.revision {
            // If an older revision's translation arrives late while we still have none, keep it as stale.
            if sameLanguage, entry.expectsTranslation, entry.translation == nil, let translation = incoming.translation {
                entry.translation = translation
                entry.translationIsStale = true
                entry.updatedAt = incoming.updatedAt
            }
            return
        }

        var updated = incoming
        if incoming.revision == entry.revision, entry.stage == .final {
            updated.stage = .final
        }
        if sameLanguage, incoming.expectsTranslation, incoming.translation == nil, let translation = entry.translation {
            updated.translation = translation
            updated.translationIsStale = incoming.revision > entry.revision || entry.translationIsStale
        }
        entry = updated
    }

    private func insertIntoHistory(_ entry: CaptionEntry) {
        if let index = history.firstIndex(where: { $0.block == entry.block }) {
            history[index] = entry
        } else {
            history.append(entry)
            history.sort { $0.block < $1.block }
        }
        if history.count > Self.maxHistoryCount {
            history.removeFirst(history.count - Self.maxHistoryCount)
        }
    }

    // MARK: - Expiry

    private func updateExpiryTimer() {
        let hasFinalized = !history.isEmpty || activeEntry?.stage == .final
        if hasFinalized && !isClosed {
            if expiryTimer == nil {
                expiryTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.handleExpiryTick()
                    }
                }
            }
        } else {
            expiryTimer?.invalidate()
            expiryTimer = nil
        }
    }

    private func handleExpiryTick() {
        guard !isClosed else { return }
        let now = Date()
        let changed = pruneExpired(now: now)
        if changed {
            cancelPresentation()
            presentedEntries = visibleEntries()
            let hasContent = !presentedEntries.isEmpty || statusText != nil || isEditMode
            if hasContent {
                renderAndLayout(showPanel: true, animated: true)
            } else {
                fadeOutPanel()
            }
            updateExpiryTimer()
        } else if !presentedEntries.isEmpty {
            updateFadeAlphas(now: now)
        }
    }

    @discardableResult
    private func pruneExpired(now: Date) -> Bool {
        let originalHistoryCount = history.count
        history.removeAll { now.timeIntervalSince($0.updatedAt) >= Self.expiryDuration }

        var activeRemoved = false
        if let active = activeEntry,
           active.stage == .final,
           now.timeIntervalSince(active.updatedAt) >= Self.expiryDuration {
            activeEntry = nil
            activeRemoved = true
        }

        return history.count != originalHistoryCount || activeRemoved
    }

    private func expiryOpacity(for row: CaptionRow, now: Date) -> CGFloat {
        let entry = row.role == .active ? activeEntry : history.first { $0.block == row.entry.block }
        guard let entry, entry.stage == .final else { return 1.0 }
        let age = now.timeIntervalSince(entry.updatedAt)
        let fadeStart = Self.expiryDuration - Self.expiryFadeWindow
        guard age > fadeStart else { return 1.0 }
        let remaining = max(0, Self.expiryDuration - age)
        return CGFloat(remaining / Self.expiryFadeWindow)
    }

    private func updateFadeAlphas(now: Date) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.35
            for (slot, item) in zip(slots, presentedEntries) {
                let targetAlpha = expiryOpacity(for: item, now: now)
                slot.animator().alphaValue = targetAlpha
            }
        }
    }

    private func fadeOutPanel() {
        guard !isEditMode else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.4
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed, !self.isEditMode else { return }
                if self.visibleEntries().isEmpty && self.statusText == nil {
                    self.panel.orderOut(nil)
                }
            }
        })
    }

    private func visibleEntries() -> [CaptionRow] {
        var result: [CaptionRow] = []
        let recentHistory = Array(history.suffix(Self.maxHistoryCount))
        if recentHistory.count == 2 {
            result.append((recentHistory[0], .olderHistory))
            result.append((recentHistory[1], .recentHistory))
        } else if recentHistory.count == 1 {
            result.append((recentHistory[0], .recentHistory))
        }
        if let active = activeEntry {
            result.append((active, .active))
        }
        return result
    }

    // MARK: - Rendering & Layout

    private func renderAndLayout(showPanel: Bool, animated: Bool = false, previousEntries: [CaptionRow] = []) {
        guard let screen = resolvedTargetScreen() else { return }
        let screenKey = OverlaySettings.screenKey(for: screen)
        activeScreenKey = screenKey
        let visible = screen.visibleFrame
        let placement = placementForScreen(key: screenKey, visibleFrame: visible)
        let width = OverlaySettings.clampedWidth(CGFloat(placement.width), for: visible)

        var previousRows: [Int: RenderedRow] = [:]
        if !previousEntries.isEmpty, panel.isVisible, !isEditMode,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            for (row, slot) in zip(previousEntries, slots) where !slot.isHidden {
                previousRows[row.entry.block] = RenderedRow(
                    stage: row.entry.stage, primary: slot.primaryLabel.stringValue,
                    original: slot.originalLabel.stringValue, minY: slot.frame.minY
                )
            }
        }
        for slot in slots {
            slot.resetTransitions()
        }

        let renderedHeight = configureContentAndMeasureHeight(forWidth: width)
        let targetFrame = OverlaySettings.frame(for: placement, height: renderedHeight, in: visible)

        let shouldDisplay = showPanel || isEditMode || !presentedEntries.isEmpty || statusText != nil
        if shouldDisplay {
            var textFaded = false
            for (row, slot) in zip(presentedEntries, slots) {
                guard let previous = previousRows[row.entry.block] else { continue }
                let finalized = previous.stage == .draft && row.entry.stage == .final
                for (label, text) in [(slot.primaryLabel, previous.primary), (slot.originalLabel, previous.original)] {
                    if CaptionTextTransition.shouldFade(from: text, to: label.stringValue, finalized: finalized) {
                        slot.fadeIn(label)
                        textFaded = true
                    }
                }
            }
            let rowsChanged = previousEntries.map(\.entry.block) != presentedEntries.map(\.entry.block)
            let animateLayout = !previousRows.isEmpty && (rowsChanged || textFaded)
            if (animated || animateLayout) && panel.frame != targetFrame {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    panel.animator().setFrame(targetFrame, display: true)
                    panel.animator().alphaValue = 1.0
                }
            } else {
                if panel.frame != targetFrame {
                    panel.setFrame(targetFrame, display: false)
                }
                panel.alphaValue = 1.0
            }
            layoutSubviews(in: NSRect(origin: .zero, size: targetFrame.size))
            if animateLayout {
                for (row, slot) in zip(presentedEntries, slots) {
                    if let previous = previousRows[row.entry.block] {
                        slot.easeVerticalMove(from: previous.minY)
                    }
                }
            }
            if isEditMode {
                panel.makeKeyAndOrderFront(nil)
            } else {
                panel.orderFrontRegardless()
            }
        }
    }

    private func configureContentAndMeasureHeight(forWidth width: CGFloat) -> CGFloat {
        let fontScale = CGFloat(settings.fontScale)
        let sideInset = isEditMode
            ? max(Self.horizontalInset, Self.resizeHandleWidth + 12)
            : Self.horizontalInset
        let textWidth = max(120, width - sideInset * 2)
        let topChromeHeight: CGFloat = isEditMode ? (Self.editBarHeight + 6) : 0

        let entries = presentedEntries
        let now = Date()

        for slot in slots.dropFirst(entries.count) {
            slot.isHidden = true
        }
        for divider in dividers {
            divider.isHidden = true
        }
        statusLabel.isHidden = true

        if !entries.isEmpty {
            var totalContentHeight: CGFloat = 0
            for (index, row) in zip(slots, entries).enumerated() {
                let (slot, item) = row
                configure(slot: slot, entry: item.entry, role: item.role, fontScale: fontScale)
                slot.isHidden = false
                slot.alphaValue = expiryOpacity(for: item, now: now)
                let slotHeight = slot.measureHeight(forWidth: textWidth, lineSpacing: Self.lineSpacing)
                totalContentHeight += slotHeight
                if index > 0 {
                    totalContentHeight += Self.entrySpacing
                }
            }
            return Self.verticalPadding * 2 + topChromeHeight + totalContentHeight
        }

        let displayStatus: String?
        if let statusText, !statusText.isEmpty {
            displayStatus = statusText
        } else if isEditMode {
            displayStatus = "字幕の表示位置と幅を調整できます"
        } else {
            displayStatus = nil
        }

        if let displayStatus {
            statusLabel.isHidden = false
            statusLabel.font = .systemFont(ofSize: round(18 * fontScale), weight: .medium)
            statusLabel.textColor = NSColor.white.withAlphaComponent(0.92)
            statusLabel.stringValue = displayStatus
            let height = Self.measureLabel(statusLabel, width: textWidth)
            return Self.verticalPadding * 2 + topChromeHeight + max(28, height)
        }

        return Self.verticalPadding * 2 + topChromeHeight + 48
    }

    private func configure(
        slot: CaptionSlotView,
        entry: CaptionEntry,
        role: SlotRole,
        fontScale: CGFloat
    ) {
        let alignment = settings.textAlignment.appKitAlignment
        slot.primaryLabel.alignment = alignment
        slot.originalLabel.alignment = alignment

        let primarySize: CGFloat
        let primaryWeight: NSFont.Weight
        let originalSize: CGFloat
        let roleAlpha: CGFloat

        switch role {
        case .active:
            primarySize = round(26 * fontScale)
            primaryWeight = .semibold
            originalSize = round(14.5 * fontScale)
            roleAlpha = 1.0
        case .recentHistory:
            primarySize = round(21 * fontScale)
            primaryWeight = .medium
            originalSize = round(13 * fontScale)
            roleAlpha = 0.78
        case .olderHistory:
            primarySize = round(19 * fontScale)
            primaryWeight = .medium
            originalSize = round(12.5 * fontScale)
            roleAlpha = 0.56
        }

        slot.configureSpeakerColumn(enabled: speakerTimeline != nil, scale: fontScale, opacity: roleAlpha)
        slot.setSpeaker(speakerLabel(for: entry))

        if !entry.expectsTranslation {
            let stageAlpha: CGFloat = entry.stage == .draft ? 0.72 : 1.0
            slot.primaryLabel.font = .systemFont(ofSize: primarySize, weight: primaryWeight)
            slot.primaryLabel.textColor = NSColor.white.withAlphaComponent(stageAlpha * roleAlpha)
            slot.primaryLabel.stringValue = entry.source
            slot.originalLabel.stringValue = ""
            return
        }

        if let translation = entry.translation {
            let stageAlpha: CGFloat
            if entry.translationIsStale {
                stageAlpha = 0.62
            } else if entry.stage == .draft {
                stageAlpha = 0.72
            } else {
                stageAlpha = 1.0
            }
            slot.primaryLabel.font = .systemFont(ofSize: primarySize, weight: primaryWeight)
            slot.primaryLabel.textColor = NSColor.white.withAlphaComponent(stageAlpha * roleAlpha)
            slot.primaryLabel.stringValue = translation

            if settings.showOriginal {
                slot.originalLabel.font = .systemFont(ofSize: originalSize, weight: .regular)
                slot.originalLabel.textColor = NSColor.white.withAlphaComponent(0.64 * roleAlpha)
                slot.originalLabel.stringValue = entry.source
            } else {
                slot.originalLabel.stringValue = ""
            }
        } else {
            // Brand-new block before first translation: show original subtly, never huge primary text.
            let pendingSize = role == .active ? round(15.5 * fontScale) : originalSize
            slot.primaryLabel.stringValue = ""
            slot.originalLabel.font = .systemFont(ofSize: pendingSize, weight: .regular)
            slot.originalLabel.textColor = NSColor.white.withAlphaComponent(0.64 * roleAlpha)
            slot.originalLabel.stringValue = entry.source
        }
    }

    private func layoutSubviews(in bounds: NSRect) {
        scrimView.frame = background.bounds
        dragSurface.frame = background.bounds
        dragSurface.isHidden = !isEditMode

        if isEditMode {
            editBar.isHidden = false
            editBar.frame = NSRect(
                x: 0,
                y: bounds.height - Self.editBarHeight,
                width: bounds.width,
                height: Self.editBarHeight
            )
            let handleHeight = max(24, bounds.height - Self.editBarHeight)
            leftHandle.isHidden = false
            leftHandle.frame = NSRect(x: 0, y: 0, width: Self.resizeHandleWidth, height: handleHeight)
            rightHandle.isHidden = false
            rightHandle.frame = NSRect(
                x: bounds.width - Self.resizeHandleWidth,
                y: 0,
                width: Self.resizeHandleWidth,
                height: handleHeight
            )
        } else {
            editBar.isHidden = true
            leftHandle.isHidden = true
            rightHandle.isHidden = true
        }

        let sideInset = isEditMode
            ? max(Self.horizontalInset, Self.resizeHandleWidth + 12)
            : Self.horizontalInset
        let textWidth = max(120, bounds.width - sideInset * 2)
        let topChromeHeight: CGFloat = isEditMode ? (Self.editBarHeight + 6) : 0
        let availableContentHeight = max(0, bounds.height - Self.verticalPadding * 2 - topChromeHeight)

        let activeSlots = slots.filter { !$0.isHidden }
        if !activeSlots.isEmpty {
            // Bottom-anchored stack: last entry (active) sits at the bottom, older entries stack upward.
            var cursorY = Self.verticalPadding
            let orderedBottomUp = activeSlots.reversed()
            var dividerIndex = 0
            for (position, slot) in orderedBottomUp.enumerated() {
                let height = slot.measureHeight(forWidth: textWidth, lineSpacing: Self.lineSpacing)
                slot.frame = NSRect(x: sideInset, y: cursorY, width: textWidth, height: height)
                slot.layoutLabels(lineSpacing: Self.lineSpacing)
                cursorY += height
                if position < activeSlots.count - 1 {
                    if dividerIndex < dividers.count {
                        let divider = dividers[dividerIndex]
                        divider.isHidden = false
                        divider.frame = NSRect(
                            x: sideInset + 20,
                            y: round(cursorY + Self.entrySpacing / 2),
                            width: max(40, textWidth - 40),
                            height: 1
                        )
                        dividerIndex += 1
                    }
                    cursorY += Self.entrySpacing
                }
            }
            while dividerIndex < dividers.count {
                dividers[dividerIndex].isHidden = true
                dividerIndex += 1
            }
        } else if !statusLabel.isHidden {
            let labelHeight = Self.measureLabel(statusLabel, width: textWidth)
            let centeredY = Self.verticalPadding + max(0, (availableContentHeight - labelHeight) / 2)
            statusLabel.frame = NSRect(x: sideInset, y: round(centeredY), width: textWidth, height: labelHeight)
            for divider in dividers {
                divider.isHidden = true
            }
        }
    }

    // MARK: - Edit Mode, Dragging, Resizing

    private func wireInteractions() {
        panel.onEscape = { [weak self] in
            self?.setEditMode(false)
        }

        editBar.onDone = { [weak self] in
            self?.setEditMode(false)
        }

        var dragInitialOrigin = NSPoint.zero
        var dragInitialMouse = NSPoint.zero

        let handleDragStart: () -> Void = { [weak self] in
            guard let self, self.isEditMode else { return }
            dragInitialOrigin = self.panel.frame.origin
            dragInitialMouse = NSEvent.mouseLocation
        }

        let handleDragMove: () -> Void = { [weak self] in
            guard let self, self.isEditMode else { return }
            let current = NSEvent.mouseLocation
            let nextOrigin = NSPoint(
                x: round(dragInitialOrigin.x + (current.x - dragInitialMouse.x)),
                y: round(dragInitialOrigin.y + (current.y - dragInitialMouse.y))
            )
            self.panel.setFrameOrigin(nextOrigin)
        }

        let handleDragEnd: () -> Void = { [weak self] in
            guard let self, self.isEditMode else { return }
            self.commitPanelFrameAndClamp()
        }

        dragSurface.onDragStart = handleDragStart
        dragSurface.onDragMove = handleDragMove
        dragSurface.onDragEnd = handleDragEnd

        editBar.onDragStart = handleDragStart
        editBar.onDragMove = handleDragMove
        editBar.onDragEnd = handleDragEnd

        var resizeInitialFrame = NSRect.zero
        var resizeInitialMouseX: CGFloat = 0

        for handle in [leftHandle, rightHandle] {
            let edge = handle.edge
            handle.onResizeStart = { [weak self] in
                guard let self, self.isEditMode else { return }
                resizeInitialFrame = self.panel.frame
                resizeInitialMouseX = NSEvent.mouseLocation.x
            }
            handle.onResizeMove = { [weak self] in
                guard let self, self.isEditMode else { return }
                let screen = OverlaySettings.screen(containing: resizeInitialFrame)
                    ?? self.resolvedTargetScreen()
                guard let visible = screen?.visibleFrame else { return }
                let dx = NSEvent.mouseLocation.x - resizeInitialMouseX
                let minW = OverlaySettings.minimumWidth
                let maxW = OverlaySettings.maxWidth(for: visible)

                let newWidth: CGFloat
                let newOriginX: CGFloat
                switch edge {
                case .left:
                    let maxAllowedX = resizeInitialFrame.maxX - minW
                    let minAllowedX = max(visible.minX, resizeInitialFrame.maxX - maxW)
                    newOriginX = min(max(resizeInitialFrame.minX + dx, minAllowedX), maxAllowedX)
                    newWidth = resizeInitialFrame.maxX - newOriginX
                case .right:
                    let maxAllowedWidth = min(maxW, visible.maxX - resizeInitialFrame.minX)
                    newOriginX = resizeInitialFrame.minX
                    newWidth = min(max(resizeInitialFrame.width + dx, minW), max(minW, maxAllowedWidth))
                }

                let newHeight = min(
                    self.configureContentAndMeasureHeight(forWidth: newWidth),
                    max(60, visible.height - OverlaySettings.screenMargin * 2)
                )
                let minY = visible.minY
                let maxY = max(minY, visible.maxY - newHeight)
                let originY = min(max(resizeInitialFrame.minY, minY), maxY)
                let resized = NSRect(
                    x: round(newOriginX),
                    y: round(originY),
                    width: round(newWidth),
                    height: round(newHeight)
                )
                self.panel.setFrame(resized, display: true)
                self.layoutSubviews(in: NSRect(origin: .zero, size: resized.size))
            }
            handle.onResizeEnd = { [weak self] in
                guard let self, self.isEditMode else { return }
                self.commitPanelFrameAndClamp()
            }
        }
    }

    private func setEditMode(_ enabled: Bool) {
        guard !isClosed, isEditMode != enabled else { return }
        if !enabled {
            let currentKey = resolvedTargetScreen().map { OverlaySettings.screenKey(for: $0) }
            if didModifyInEditMode || currentKey.map({ settings.placements[$0] == nil }) ?? false {
                saveCurrentPlacement()
            }
            didModifyInEditMode = false
        } else {
            didModifyInEditMode = false
        }

        isEditMode = enabled
        panel.allowsKeyFocus = enabled
        panel.ignoresMouseEvents = !enabled

        background.layer?.borderWidth = enabled ? 2 : 1
        background.layer?.borderColor = enabled
            ? NSColor.controlAccentColor.withAlphaComponent(0.92).cgColor
            : NSColor.white.withAlphaComponent(0.14).cgColor

        if enabled {
            NSApp.activate()
            renderAndLayout(showPanel: true)
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.resignKey()
            let hasContent = !visibleEntries().isEmpty || statusText != nil
            if hasContent {
                renderAndLayout(showPanel: true)
            } else {
                panel.orderOut(nil)
            }
        }

        menuController.rebuildMenu()
    }

    private func commitPanelFrameAndClamp() {
        guard let targetScreen = OverlaySettings.screen(containing: panel.frame) ?? resolvedTargetScreen() else {
            return
        }
        didModifyInEditMode = true
        let key = OverlaySettings.screenKey(for: targetScreen)
        preferredScreenKey = key
        activeScreenKey = key
        settings.lastScreenKey = key

        let visible = targetScreen.visibleFrame
        let clampedW = OverlaySettings.clampedWidth(panel.frame.width, for: visible)
        let neededHeight = configureContentAndMeasureHeight(forWidth: clampedW)
        let provisional = OverlaySettings.placement(from: panel.frame, in: visible)
        let clampedFrame = OverlaySettings.frame(for: provisional, height: neededHeight, in: visible)

        panel.setFrame(clampedFrame, display: true)
        layoutSubviews(in: NSRect(origin: .zero, size: clampedFrame.size))

        let finalPlacement = OverlaySettings.placement(from: clampedFrame, in: visible)
        settings.placements[key] = finalPlacement
        settings.save(to: settingsURL)
        menuController.rebuildMenu()
    }

    private func saveCurrentPlacement() {
        guard let screen = OverlaySettings.screen(containing: panel.frame) ?? resolvedTargetScreen() else {
            return
        }
        let key = OverlaySettings.screenKey(for: screen)
        preferredScreenKey = key
        activeScreenKey = key
        settings.lastScreenKey = key
        settings.placements[key] = OverlaySettings.placement(from: panel.frame, in: screen.visibleFrame)
        settings.save(to: settingsURL)
    }

    // MARK: - Multi-Display & Persistence

    private func applyInitialPlacement() {
        guard let screen = resolvedTargetScreen() else { return }
        let key = OverlaySettings.screenKey(for: screen)
        activeScreenKey = key
        let visible = screen.visibleFrame
        let placement = placementForScreen(key: key, visibleFrame: visible)
        let frame = OverlaySettings.frame(for: placement, height: 96, in: visible)
        panel.setFrame(frame, display: false)
        layoutSubviews(in: NSRect(origin: .zero, size: frame.size))
    }

    private func resolvedTargetScreen() -> NSScreen? {
        if let preferred = OverlaySettings.screen(forKey: preferredScreenKey) {
            return preferred
        }
        if let current = OverlaySettings.screen(forKey: activeScreenKey) {
            return current
        }
        return panel.screen ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func placementForScreen(key: String, visibleFrame: NSRect) -> ScreenPlacement {
        if let saved = settings.placements[key] {
            return saved
        }
        return OverlaySettings.defaultPlacement(for: visibleFrame, position: .bottomCenter)
    }

    private func moveToScreen(withKey key: String) {
        guard let screen = OverlaySettings.screen(forKey: key) else { return }
        preferredScreenKey = key
        activeScreenKey = key
        settings.lastScreenKey = key
        if settings.placements[key] == nil {
            settings.placements[key] = OverlaySettings.defaultPlacement(for: screen.visibleFrame, position: .bottomCenter)
        }
        settings.save(to: settingsURL)
        renderAndLayout(showPanel: panel.isVisible || isEditMode || !visibleEntries().isEmpty || statusText != nil)
        menuController.rebuildMenu()
    }

    private func resetPosition(_ position: OverlayPresetPosition) {
        guard let screen = resolvedTargetScreen() else { return }
        let key = OverlaySettings.screenKey(for: screen)
        let visible = screen.visibleFrame
        let defaultWidth = OverlaySettings.defaultWidth(for: visible)
        let height = configureContentAndMeasureHeight(forWidth: defaultWidth)
        let placement = OverlaySettings.defaultPlacement(for: visible, position: position, height: height)
        preferredScreenKey = key
        activeScreenKey = key
        settings.lastScreenKey = key
        settings.placements[key] = placement
        settings.save(to: settingsURL)
        renderAndLayout(showPanel: panel.isVisible || isEditMode || !visibleEntries().isEmpty || statusText != nil)
        menuController.rebuildMenu()
    }

    private func toggleShowOriginal() {
        guard expectsTranslation else { return }
        settings.showOriginal.toggle()
        applyAppearanceSettings()
    }

    private func setFontScale(_ scale: Double) {
        settings.fontScale = scale
        applyAppearanceSettings()
    }

    private func setTextAlignment(_ alignment: OverlayTextAlignment) {
        settings.textAlignment = alignment
        applyAppearanceSettings()
    }

    private func applyAppearanceSettings() {
        settings.save(to: settingsURL)
        renderAndLayout(showPanel: panel.isVisible)
        menuController.rebuildMenu()
    }

    private func observeScreenChanges() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenParametersChanged()
            }
        }
    }

    private func handleScreenParametersChanged() {
        guard !isClosed else { return }
        menuController.rebuildMenu()
        renderAndLayout(showPanel: panel.isVisible || isEditMode)
    }

    // MARK: - Menu Bar

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let symbol = NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: "jimaku") {
                symbol.isTemplate = true
                button.image = symbol
                button.title = ""
            } else {
                button.title = "jimaku"
            }
            button.toolTip = "jimaku"
        }

        menuController.stateProvider = { [weak self] in
            guard let self else {
                return OverlayMenuState(
                    isEditMode: false,
                    expectsTranslation: true,
                    showOriginal: true,
                    fontScale: 1.0,
                    textAlignment: .center,
                    currentScreenKey: nil
                )
            }
            let currentKey = self.resolvedTargetScreen().map { OverlaySettings.screenKey(for: $0) }
            return OverlayMenuState(
                isEditMode: self.isEditMode,
                expectsTranslation: self.expectsTranslation,
                showOriginal: self.settings.showOriginal,
                fontScale: self.settings.fontScale,
                textAlignment: self.settings.textAlignment,
                currentScreenKey: currentKey
            )
        }
        menuController.onToggleEditMode = { [weak self] in
            guard let self else { return }
            self.setEditMode(!self.isEditMode)
        }
        menuController.onSelectScreen = { [weak self] key in
            self?.moveToScreen(withKey: key)
        }
        menuController.onResetPosition = { [weak self] position in
            self?.resetPosition(position)
        }
        menuController.onToggleShowOriginal = { [weak self] in
            self?.toggleShowOriginal()
        }
        menuController.onSelectFontScale = { [weak self] scale in
            self?.setFontScale(scale)
        }
        menuController.onSelectTextAlignment = { [weak self] alignment in
            self?.setTextAlignment(alignment)
        }
        menuController.onQuit = { [weak self] in
            guard let self else { return }
            if let onQuit = self.onQuit {
                onQuit()
            } else {
                NSApp.terminate(nil)
            }
        }

        menuController.rebuildMenu()
        item.menu = menuController.menu
        statusItem = item
    }

    // MARK: - Helpers

    fileprivate static func makeLabel() -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.alignment = .center
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.cell?.usesSingleLineMode = false
        label.cell?.wraps = true
        return label
    }

    fileprivate static func measureLabel(_ label: NSTextField, width: CGFloat) -> CGFloat {
        guard !label.stringValue.isEmpty else { return 0 }
        let bounds = NSRect(x: 0, y: 0, width: width, height: 2_000)
        return ceil(label.cell?.cellSize(forBounds: bounds).height ?? 0) + 2
    }
}

// MARK: - Supporting Views & Panel

@MainActor
private final class OverlayPanel: NSPanel {
    var allowsKeyFocus = false
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

@MainActor
final class CaptionSlotView: NSView {
    private static let textFadeKey = "captionFade"
    private static let rowMoveKey = "captionMove"

    let primaryLabel = CaptionOverlay.makeLabel()
    let originalLabel = CaptionOverlay.makeLabel()
    let speakerBadge = NSView()
    let speakerText = NSTextField(labelWithString: "")
    private var speakerInset: CGFloat = 0
    private var badgeSize: NSSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        primaryLabel.wantsLayer = true
        originalLabel.wantsLayer = true
        speakerBadge.wantsLayer = true
        speakerBadge.isHidden = true
        speakerText.alignment = .center
        speakerBadge.addSubview(speakerText)
        addSubview(speakerBadge)
        addSubview(primaryLabel)
        addSubview(originalLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configureSpeakerColumn(enabled: Bool, scale: CGFloat, opacity: CGFloat) {
        // Reserve the same width for pending, anonymous and matched labels.
        speakerInset = enabled ? round(74 * scale) : 0
        badgeSize = enabled ? NSSize(width: round(62 * scale), height: round(24 * scale)) : .zero
        speakerText.font = .systemFont(ofSize: round(14 * scale), weight: .semibold)
        speakerBadge.layer?.cornerRadius = round(7 * scale)
        speakerBadge.alphaValue = opacity
    }

    func setSpeaker(_ label: LiveSpeakerLabel?) {
        guard speakerInset > 0, let label else {
            speakerBadge.isHidden = true
            speakerText.stringValue = ""
            return
        }
        let color: NSColor
        switch label {
        case .myself:
            color = NSColor(srgbRed: 0.51, green: 0.96, blue: 0.77, alpha: 1)
        case .speaker(let number):
            let hues: [CGFloat] = [0.57, 0.10, 0.77, 0.95, 0.49, 0.16, 0.69, 0.04]
            color = NSColor(calibratedHue: hues[(number - 1) % hues.count], saturation: 0.39, brightness: 1, alpha: 1)
        case .multiple:
            color = .white
        }
        speakerText.stringValue = label.title
        speakerText.textColor = color
        speakerBadge.layer?.backgroundColor = color.withAlphaComponent(0.15).cgColor
        speakerBadge.isHidden = false
    }

    func resetTransitions() {
        primaryLabel.layer?.removeAnimation(forKey: Self.textFadeKey)
        originalLabel.layer?.removeAnimation(forKey: Self.textFadeKey)
        layer?.removeAnimation(forKey: Self.rowMoveKey)
    }

    func fadeIn(_ label: NSTextField) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.70
        fade.toValue = 1.0
        fade.duration = 0.12
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        label.layer?.add(fade, forKey: Self.textFadeKey)
    }

    func easeVerticalMove(from previousY: CGFloat) {
        // Ease only the last few points so rows cannot slide over adjacent text.
        let offset = min(6, max(-6, previousY - frame.minY))
        guard offset != 0 else { return }
        let move = CABasicAnimation(keyPath: "position.y")
        move.isAdditive = true
        move.fromValue = offset
        move.toValue = 0
        move.duration = 0.18
        move.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(move, forKey: Self.rowMoveKey)
    }

    func measureHeight(forWidth availableWidth: CGFloat, lineSpacing: CGFloat) -> CGFloat {
        let width = availableWidth - speakerInset
        let primaryHeight = CaptionOverlay.measureLabel(primaryLabel, width: width)
        let originalHeight = CaptionOverlay.measureLabel(originalLabel, width: width)
        let gap = primaryHeight > 0 && originalHeight > 0 ? lineSpacing : 0
        return max(badgeSize.height, primaryHeight + gap + originalHeight)
    }

    func layoutLabels(lineSpacing: CGFloat) {
        let width = bounds.width - speakerInset
        let primaryHeight = CaptionOverlay.measureLabel(primaryLabel, width: width)
        let originalHeight = CaptionOverlay.measureLabel(originalLabel, width: width)
        let gap: CGFloat = (primaryHeight > 0 && originalHeight > 0) ? lineSpacing : 0

        originalLabel.isHidden = originalHeight == 0
        primaryLabel.isHidden = primaryHeight == 0

        let y = round((bounds.height - primaryHeight - gap - originalHeight) / 2)
        originalLabel.frame = NSRect(x: speakerInset, y: y, width: width, height: originalHeight)
        primaryLabel.frame = NSRect(x: speakerInset, y: y + originalHeight + gap, width: width, height: primaryHeight)
        if speakerInset > 0 {
            let topLabel = primaryHeight > 0 ? primaryLabel : originalLabel
            let lineHeight = min(topLabel.frame.height, ceil((topLabel.font?.pointSize ?? 14) * 1.35))
            let badgeY = min(bounds.height - badgeSize.height,
                             max(0, round(topLabel.frame.maxY - (lineHeight + badgeSize.height) / 2)))
            speakerBadge.frame = NSRect(origin: NSPoint(x: 0, y: badgeY), size: badgeSize)
            let height = ceil(speakerText.cell?.cellSize.height ?? badgeSize.height)
            speakerText.frame = NSRect(x: 0, y: round((badgeSize.height - height) / 2),
                                       width: badgeSize.width, height: height)
        }
    }
}

@MainActor
private final class OverlayDragSurface: NSView {
    var onDragStart: (() -> Void)?
    var onDragMove: (() -> Void)?
    var onDragEnd: (() -> Void)?

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        NSCursor.closedHand.push()
        onDragStart?()
    }

    override func mouseDragged(with event: NSEvent) {
        onDragMove?()
    }

    override func mouseUp(with event: NSEvent) {
        NSCursor.pop()
        onDragEnd?()
    }
}

@MainActor
private final class OverlayEditBar: NSView {
    var onDone: (() -> Void)?
    var onDragStart: (() -> Void)?
    var onDragMove: (() -> Void)?
    var onDragEnd: (() -> Void)?

    private let titleLabel: NSTextField
    private let doneButton: NSButton
    private let separator: NSView

    override init(frame frameRect: NSRect) {
        titleLabel = NSTextField(labelWithString: "ドラッグで移動・左右端で幅変更・Escで確定")
        doneButton = NSButton(title: "完了", target: nil, action: nil)
        separator = NSView()
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor

        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.86)
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        doneButton.bezelStyle = .rounded
        doneButton.controlSize = .small
        doneButton.font = .systemFont(ofSize: 12, weight: .semibold)
        doneButton.target = self
        doneButton.action = #selector(doneClicked)
        addSubview(doneButton)

        separator.wantsLayer = true
        separator.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        addSubview(separator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let buttonWidth: CGFloat = 58
        let buttonHeight: CGFloat = 22
        let padding: CGFloat = 10
        doneButton.frame = NSRect(
            x: bounds.width - buttonWidth - padding,
            y: round((bounds.height - buttonHeight) / 2),
            width: buttonWidth,
            height: buttonHeight
        )
        let labelHeight: CGFloat = 16
        titleLabel.frame = NSRect(
            x: padding + 2,
            y: round((bounds.height - labelHeight) / 2),
            width: max(40, doneButton.frame.minX - padding * 2),
            height: labelHeight
        )
        separator.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if doneButton.frame.contains(local) {
            return doneButton
        }
        return self
    }

    @objc private func doneClicked() {
        onDone?()
    }

    override func mouseDown(with event: NSEvent) {
        onDragStart?()
    }

    override func mouseDragged(with event: NSEvent) {
        onDragMove?()
    }

    override func mouseUp(with event: NSEvent) {
        onDragEnd?()
    }
}

@MainActor
private final class OverlayResizeHandle: NSView {
    enum Edge {
        case left
        case right
    }

    let edge: Edge
    var onResizeStart: (() -> Void)?
    var onResizeMove: (() -> Void)?
    var onResizeEnd: (() -> Void)?

    private let gripView = NSView()
    private var isHighlighted = false {
        didSet {
            gripView.layer?.backgroundColor = NSColor.white
                .withAlphaComponent(isHighlighted ? 0.90 : 0.45).cgColor
        }
    }

    init(edge: Edge) {
        self.edge = edge
        super.init(frame: .zero)
        gripView.wantsLayer = true
        gripView.layer?.cornerRadius = 2
        gripView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.45).cgColor
        addSubview(gripView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let gripWidth: CGFloat = 4
        let gripHeight = min(38, max(18, bounds.height - 16))
        gripView.frame = NSRect(
            x: round((bounds.width - gripWidth) / 2),
            y: round((bounds.height - gripHeight) / 2),
            width: gripWidth,
            height: gripHeight
        )
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        isHighlighted = true
        NSCursor.resizeLeftRight.set()
    }

    override func mouseExited(with event: NSEvent) {
        isHighlighted = false
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        isHighlighted = true
        onResizeStart?()
    }

    override func mouseDragged(with event: NSEvent) {
        onResizeMove?()
    }

    override func mouseUp(with event: NSEvent) {
        isHighlighted = false
        onResizeEnd?()
    }
}

// MARK: - Menu Controller

private struct OverlayMenuState {
    let isEditMode: Bool
    let expectsTranslation: Bool
    let showOriginal: Bool
    let fontScale: Double
    let textAlignment: OverlayTextAlignment
    let currentScreenKey: String?
}

@MainActor
private final class OverlayMenuController: NSObject, NSMenuDelegate {
    let menu: NSMenu

    var stateProvider: (() -> OverlayMenuState)?
    var onToggleEditMode: (() -> Void)?
    var onSelectScreen: ((String) -> Void)?
    var onResetPosition: ((OverlayPresetPosition) -> Void)?
    var onToggleShowOriginal: (() -> Void)?
    var onSelectFontScale: ((Double) -> Void)?
    var onSelectTextAlignment: ((OverlayTextAlignment) -> Void)?
    var onQuit: (() -> Void)?

    override init() {
        menu = NSMenu()
        menu.autoenablesItems = false
        super.init()
        menu.delegate = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    func rebuildMenu() {
        let state = stateProvider?() ?? OverlayMenuState(
            isEditMode: false,
            expectsTranslation: true,
            showOriginal: true,
            fontScale: OverlayFontSizePreset.standard.scale,
            textAlignment: .center,
            currentScreenKey: nil
        )

        menu.removeAllItems()

        let editTitle = state.isEditMode ? "配置を確定（クリック透過へ戻す）" : "位置を調整"
        let editItem = NSMenuItem(title: editTitle, action: #selector(handleToggleEditMode), keyEquivalent: "")
        editItem.target = self
        menu.addItem(editItem)

        let displaysRoot = NSMenuItem(title: "ディスプレイへ移動", action: nil, keyEquivalent: "")
        let displaysMenu = NSMenu()
        displaysMenu.autoenablesItems = false
        let screens = NSScreen.screens
        let nameCounts = Dictionary(grouping: screens, by: \.localizedName).mapValues(\.count)
        var seenNames: [String: Int] = [:]
        for screen in screens {
            let key = OverlaySettings.screenKey(for: screen)
            let baseName = screen.localizedName
            let displayTitle: String
            if (nameCounts[baseName] ?? 0) > 1 {
                let count = (seenNames[baseName] ?? 0) + 1
                seenNames[baseName] = count
                displayTitle = "\(baseName) (\(count))"
            } else {
                displayTitle = baseName
            }
            let item = NSMenuItem(title: displayTitle, action: #selector(handleSelectScreen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key
            item.state = (key == state.currentScreenKey) ? .on : .off
            displaysMenu.addItem(item)
        }
        if screens.isEmpty {
            let empty = NSMenuItem(title: "利用可能なディスプレイなし", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            displaysMenu.addItem(empty)
        }
        displaysRoot.submenu = displaysMenu
        menu.addItem(displaysRoot)

        let resetRoot = NSMenuItem(title: "位置をリセット", action: nil, keyEquivalent: "")
        let resetMenu = NSMenu()
        resetMenu.autoenablesItems = false
        let bottomItem = NSMenuItem(title: "下中央", action: #selector(handleResetBottom), keyEquivalent: "")
        bottomItem.target = self
        let topItem = NSMenuItem(title: "上中央", action: #selector(handleResetTop), keyEquivalent: "")
        topItem.target = self
        resetMenu.addItem(bottomItem)
        resetMenu.addItem(topItem)
        resetRoot.submenu = resetMenu
        menu.addItem(resetRoot)

        let originalItem = NSMenuItem(title: "原文を表示", action: #selector(handleToggleOriginal), keyEquivalent: "")
        originalItem.target = self
        originalItem.state = state.showOriginal ? .on : .off
        originalItem.isEnabled = state.expectsTranslation
        menu.addItem(originalItem)

        let fontRoot = NSMenuItem(title: "文字サイズ", action: nil, keyEquivalent: "")
        let fontMenu = NSMenu()
        fontMenu.autoenablesItems = false
        let activePreset = OverlayFontSizePreset.closest(to: state.fontScale)
        for preset in OverlayFontSizePreset.allCases {
            let item = NSMenuItem(title: preset.title, action: #selector(handleSelectFontSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: preset.scale)
            item.state = (preset == activePreset) ? .on : .off
            fontMenu.addItem(item)
        }
        fontRoot.submenu = fontMenu
        menu.addItem(fontRoot)

        let alignmentRoot = NSMenuItem(title: "文字揃え", action: nil, keyEquivalent: "")
        let alignmentMenu = NSMenu()
        alignmentMenu.autoenablesItems = false
        for alignment in OverlayTextAlignment.allCases {
            let item = NSMenuItem(
                title: alignment.title, action: #selector(handleSelectTextAlignment(_:)), keyEquivalent: ""
            )
            item.target = self
            item.representedObject = alignment.rawValue
            item.state = (alignment == state.textAlignment) ? .on : .off
            alignmentMenu.addItem(item)
        }
        alignmentRoot.submenu = alignmentMenu
        menu.addItem(alignmentRoot)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "終了", action: #selector(handleQuit), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleToggleEditMode() {
        onToggleEditMode?()
    }

    @objc private func handleSelectScreen(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        onSelectScreen?(key)
    }

    @objc private func handleResetBottom() {
        onResetPosition?(.bottomCenter)
    }

    @objc private func handleResetTop() {
        onResetPosition?(.topCenter)
    }

    @objc private func handleToggleOriginal() {
        onToggleShowOriginal?()
    }

    @objc private func handleSelectFontSize(_ sender: NSMenuItem) {
        guard let scale = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        onSelectFontScale?(scale)
    }

    @objc private func handleSelectTextAlignment(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String,
              let alignment = OverlayTextAlignment(rawValue: value) else { return }
        onSelectTextAlignment?(alignment)
    }

    @objc private func handleQuit() {
        onQuit?()
    }
}
