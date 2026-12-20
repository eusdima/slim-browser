import AppKit
import Foundation
import SlimCore

// MARK: - Live Menu Bar HUD ViewController (Pure AppKit)

@MainActor
final class HUDViewController: NSViewController {
    private let coordinator: BrowserCoordinator
    private let onQuit: () -> Void

    private let ramLabel = NSTextField(labelWithString: "RAM: -- / -- MB")
    private let breakdownLabel = NSTextField(labelWithString: "Daemon: -- | Lightpanda: -- | WebKit: --")
    private let ramBar = NSProgressIndicator()
    private let tabsStack = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "No open tabs. Run `slim open <url>` to start.")
    private var refreshTimer: Timer?

    init(coordinator: BrowserCoordinator, onQuit: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onQuit = onQuit
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 420))
        self.view = root

        // Header
        let titleLabel = NSTextField(labelWithString: "⚡ Slim Browser Daemon")
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .bold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let hibernateAllBtn = NSButton(title: "Hibernate Idle", target: self, action: #selector(handleHibernateIdle))
        hibernateAllBtn.bezelStyle = .rounded
        hibernateAllBtn.controlSize = .small
        hibernateAllBtn.translatesAutoresizingMaskIntoConstraints = false

        ramLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        ramLabel.translatesAutoresizingMaskIntoConstraints = false

        ramBar.isIndeterminate = false
        ramBar.minValue = 0
        ramBar.maxValue = 100
        ramBar.doubleValue = 0
        ramBar.controlSize = .small
        ramBar.translatesAutoresizingMaskIntoConstraints = false

        breakdownLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        breakdownLabel.textColor = .secondaryLabelColor
        breakdownLabel.translatesAutoresizingMaskIntoConstraints = false

        let topSep = NSBox()
        topSep.boxType = .separator
        topSep.translatesAutoresizingMaskIntoConstraints = false

        // Scrollable Tab List
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        tabsStack.orientation = .vertical
        tabsStack.alignment = .leading
        tabsStack.spacing = 6
        tabsStack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        tabsStack.translatesAutoresizingMaskIntoConstraints = false

        let clipDoc = FlippedView()
        clipDoc.translatesAutoresizingMaskIntoConstraints = false
        clipDoc.addSubview(tabsStack)
        scrollView.documentView = clipDoc

        emptyLabel.font = NSFont.systemFont(ofSize: 11)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        let bottomSep = NSBox()
        bottomSep.boxType = .separator
        bottomSep.translatesAutoresizingMaskIntoConstraints = false

        // Footer
        let footerInfo = NSTextField(labelWithString: "Socket: \(SlimConstants.defaultSocketPath)")
        footerInfo.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        footerInfo.textColor = .tertiaryLabelColor
        footerInfo.lineBreakMode = .byTruncatingMiddle
        footerInfo.translatesAutoresizingMaskIntoConstraints = false

        let quitBtn = NSButton(title: "Quit slimd", target: self, action: #selector(handleQuit))
        quitBtn.bezelStyle = .rounded
        quitBtn.controlSize = .small
        quitBtn.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(titleLabel)
        root.addSubview(hibernateAllBtn)
        root.addSubview(ramLabel)
        root.addSubview(ramBar)
        root.addSubview(breakdownLabel)
        root.addSubview(topSep)
        root.addSubview(scrollView)
        root.addSubview(bottomSep)
        root.addSubview(footerInfo)
        root.addSubview(quitBtn)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),

            hibernateAllBtn.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            hibernateAllBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            ramLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            ramLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            ramLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            ramBar.topAnchor.constraint(equalTo: ramLabel.bottomAnchor, constant: 4),
            ramBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            ramBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            breakdownLabel.topAnchor.constraint(equalTo: ramBar.bottomAnchor, constant: 4),
            breakdownLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            breakdownLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            topSep.topAnchor.constraint(equalTo: breakdownLabel.bottomAnchor, constant: 8),
            topSep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topSep.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: topSep.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomSep.topAnchor),

            clipDoc.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            tabsStack.topAnchor.constraint(equalTo: clipDoc.topAnchor),
            tabsStack.leadingAnchor.constraint(equalTo: clipDoc.leadingAnchor),
            tabsStack.trailingAnchor.constraint(equalTo: clipDoc.trailingAnchor),
            tabsStack.bottomAnchor.constraint(equalTo: clipDoc.bottomAnchor),

            bottomSep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomSep.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomSep.bottomAnchor.constraint(equalTo: quitBtn.topAnchor, constant: -8),

            quitBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            quitBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),

            footerInfo.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            footerInfo.centerYAnchor.constraint(equalTo: quitBtn.centerYAnchor),
            footerInfo.trailingAnchor.constraint(lessThanOrEqualTo: quitBtn.leadingAnchor, constant: -8),
        ])
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopRefreshing()
    }

    func startRefreshing() {
        refreshNow()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
    }

    func stopRefreshing() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    func refreshNow() {
        Task {
            let stats = await coordinator.stats()
            let tabs = await coordinator.listTabs()
            await MainActor.run {
                self.render(stats: stats, tabs: tabs)
            }
        }
    }

    private func render(stats: ResourceStats, tabs: [TabInfo]) {
        let mb = 1024.0 * 1024.0
        let totalMB = Double(stats.totalFootprintBytes) / mb
        let budgetMB = max(1.0, Double(stats.ramBudgetBytes) / mb)
        let daemonMB = Double(stats.daemonFootprintBytes) / mb
        let lpMB = Double(stats.lightpandaFootprintBytes) / mb
        let wkMB = Double(stats.webkitFootprintBytes) / mb

        ramLabel.stringValue = String(format: "RAM: %.1f / %.0f MB  (%d tabs, %d sleeping)", totalMB, budgetMB, stats.totalTabs, stats.hibernatedTabs)
        ramBar.doubleValue = min(100.0, (totalMB / budgetMB) * 100.0)
        breakdownLabel.stringValue = String(format: "Daemon: %.1fM | Lightpanda: %.1fM | WebKit: %.1fM", daemonMB, lpMB, wkMB)

        for view in tabsStack.arrangedSubviews {
            tabsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        if tabs.isEmpty {
            tabsStack.addArrangedSubview(emptyLabel)
            return
        }

        for tab in tabs {
            tabsStack.addArrangedSubview(makeTabRow(tab))
        }
    }

    private func makeTabRow(_ tab: TabInfo) -> NSView {
        let row = NSView()
        row.wantsLayer = true
        row.layer?.cornerRadius = 6
        row.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55).cgColor
        row.translatesAutoresizingMaskIntoConstraints = false

        let statusDot: String
        switch tab.status {
        case .active: statusDot = "🟢"
        case .suspended: statusDot = "🟡"
        case .hibernated: statusDot = "💤"
        case .waitingForHuman: statusDot = "⚠️"
        }

        let badge = NSTextField(labelWithString: "\(statusDot) [\(tab.tier.label)]")
        badge.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        badge.translatesAutoresizingMaskIntoConstraints = false

        let displayTitle = tab.title.isEmpty ? tab.url : tab.title
        let titleField = NSTextField(labelWithString: displayTitle)
        titleField.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.translatesAutoresizingMaskIntoConstraints = false

        let urlField = NSTextField(labelWithString: "\(tab.id) • \(tab.url)")
        urlField.font = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .regular)
        urlField.textColor = .secondaryLabelColor
        urlField.lineBreakMode = .byTruncatingMiddle
        urlField.translatesAutoresizingMaskIntoConstraints = false

        let takeoverBtn = NSButton(title: "Take Over", target: self, action: #selector(handleTakeover(_:)))
        takeoverBtn.bezelStyle = .rounded
        takeoverBtn.controlSize = .mini
        takeoverBtn.identifier = NSUserInterfaceItemIdentifier(tab.id)
        takeoverBtn.translatesAutoresizingMaskIntoConstraints = false

        let sleepBtn = NSButton(title: "Sleep", target: self, action: #selector(handleSleep(_:)))
        sleepBtn.bezelStyle = .rounded
        sleepBtn.controlSize = .mini
        sleepBtn.isEnabled = (tab.status != .hibernated && tab.status != .waitingForHuman)
        sleepBtn.identifier = NSUserInterfaceItemIdentifier(tab.id)
        sleepBtn.translatesAutoresizingMaskIntoConstraints = false

        let closeBtn = NSButton(title: "×", target: self, action: #selector(handleClose(_:)))
        closeBtn.bezelStyle = .rounded
        closeBtn.controlSize = .mini
        closeBtn.identifier = NSUserInterfaceItemIdentifier(tab.id)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false

        row.addSubview(badge)
        row.addSubview(titleField)
        row.addSubview(urlField)
        row.addSubview(takeoverBtn)
        row.addSubview(sleepBtn)
        row.addSubview(closeBtn)

        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: 366),
            row.heightAnchor.constraint(equalToConstant: 44),

            badge.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 8),
            badge.topAnchor.constraint(equalTo: row.topAnchor, constant: 6),

            closeBtn.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -6),
            closeBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 22),

            sleepBtn.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -4),
            sleepBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            takeoverBtn.trailingAnchor.constraint(equalTo: sleepBtn.leadingAnchor, constant: -4),
            takeoverBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            titleField.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 6),
            titleField.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: takeoverBtn.leadingAnchor, constant: -6),

            urlField.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 8),
            urlField.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 3),
            urlField.trailingAnchor.constraint(lessThanOrEqualTo: takeoverBtn.leadingAnchor, constant: -6),
        ])

        return row
    }

    @objc private func handleHibernateIdle() {
        Task {
            _ = await coordinator.hibernateAllIdle()
            await MainActor.run { self.refreshNow() }
        }
    }

    @objc private func handleTakeover(_ sender: NSButton) {
        guard let tabId = sender.identifier?.rawValue else { return }
        Task {
            _ = try? await coordinator.requestTakeover(
                TakeoverRequest(tabId: tabId, reason: "Opened from Menu Bar HUD", wait: false)
            )
            await MainActor.run { self.refreshNow() }
        }
    }

    @objc private func handleSleep(_ sender: NSButton) {
        guard let tabId = sender.identifier?.rawValue else { return }
        Task {
            try? await coordinator.hibernateTab(tabId: tabId)
            await MainActor.run { self.refreshNow() }
        }
    }

    @objc private func handleClose(_ sender: NSButton) {
        guard let tabId = sender.identifier?.rawValue else { return }
        Task {
            await coordinator.closeTab(tabId: tabId)
            await MainActor.run { self.refreshNow() }
        }
    }

    @objc private func handleQuit() {
        onQuit()
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Daemon AppDelegate

@MainActor
final class SlimDaemonDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var hudController: HUDViewController?
    private var coordinator: BrowserCoordinator?
    private var server: ControlServer?
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupSignals()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let ramBudget = UInt64(ProcessInfo.processInfo.environment["SLIM_RAM_BUDGET_MB"] ?? "") ?? SlimConstants.defaultRAMBudgetMB
                let port = UInt16(ProcessInfo.processInfo.environment["SLIM_HTTP_PORT"] ?? "") ?? SlimConstants.defaultHTTPPort
                let socketPath = ProcessInfo.processInfo.environment["SLIM_SOCKET_PATH"] ?? SlimConstants.defaultSocketPath
                let hardened = HardenedConfig.fromEnvironment()

                let coord = try await BrowserCoordinator.create(ramBudgetMB: ramBudget, hardened: hardened)
                self.coordinator = coord

                await coord.setStateChangeHandler { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        self.updateStatusBadge()
                        if self.popover.isShown {
                            self.hudController?.refreshNow()
                        }
                    }
                }

                let srv = ControlServer(coordinator: coord, socketPath: socketPath, httpPort: port, hardened: hardened)
                try srv.start()
                self.server = srv

                self.setupStatusBar(coordinator: coord)
                self.updateStatusBadge()

                if hardened.enabled {
                    fputs("[slimd] Ready (pid=\(getpid()), unix=\(socketPath), mode=bfc-hardened, allow=\(hardened.allowedHost):\(hardened.allowedPort))\n", stderr)
                } else {
                    fputs("[slimd] Ready (pid=\(getpid()), unix=\(socketPath), http=127.0.0.1:\(port))\n", stderr)
                }
            } catch {
                fputs("[slimd] Fatal startup error: \(error.localizedDescription)\n", stderr)
                NSApp.terminate(nil)
            }
        }
    }

    private func setupStatusBar(coordinator: BrowserCoordinator) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "⚡"
        item.button?.action = #selector(togglePopover(_:))
        item.button?.target = self
        self.statusItem = item

        let hud = HUDViewController(coordinator: coordinator) { [weak self] in
            self?.gracefulShutdown()
        }
        self.hudController = hud

        popover.contentViewController = hud
        popover.delegate = self
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 390, height: 420)
    }

    func popoverWillShow(_ notification: Notification) {
        hudController?.startRefreshing()
    }

    func popoverDidClose(_ notification: Notification) {
        hudController?.stopRefreshing()
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func updateStatusBadge() {
        guard let coord = coordinator else { return }
        Task {
            let stats = await coord.stats()
            await MainActor.run {
                if stats.waitingForHumanTabs > 0 {
                    self.statusItem?.button?.title = "⚡⚠️\(stats.waitingForHumanTabs)"
                } else {
                    self.statusItem?.button?.title = "⚡"
                }
            }
        }
    }

    private func setupSignals() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.gracefulShutdown()
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func gracefulShutdown() {
        fputs("[slimd] Shutting down cleanly...\n", stderr)
        server?.stop()
        Task { @MainActor in
            if let coord = self.coordinator {
                await coord.shutdown()
            }
            NSApp.terminate(nil)
        }
    }
}

// MARK: - Entrypoint

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = SlimDaemonDelegate()
app.delegate = delegate
app.run()
