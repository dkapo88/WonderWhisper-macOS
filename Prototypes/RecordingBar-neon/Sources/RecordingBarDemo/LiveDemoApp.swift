import AppKit
import RecordingBarNeon

/// On-demand interactive macOS demo application for Dane to run manually whenever he wants
/// to feel the live floating pill, hover timer, click Cancel/Finish, and trigger every state.
///
/// Never launched automatically during headless offscreen rendering or benchmarking.
@MainActor
public final class LiveDemoApp: NSObject, NSApplicationDelegate {
    private var controller: RecordingBarOverlayController!
    private var panel: NSWindow!
    private var speechTimer: Timer?
    private var speechClock: Double = 0
    private var syntheticSpeechActive = true

    public static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = LiveDemoApp()
        app.delegate = delegate
        app.run()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        controller = RecordingBarOverlayController(placementEdge: .topCenter)
        controller.onCancel = { [weak self] in
            self?.syntheticSpeechActive = false
            self?.controller.setState(.cancelled)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                self?.controller.setState(.dismissing)
            }
        }
        controller.onFinish = { [weak self] in
            self?.syntheticSpeechActive = false
            self?.controller.setState(.processing(label: "Transcribing"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                self?.controller.setState(.done(label: "Inserted"))
            }
        }

        buildControlWindow()
        controller.setState(.appearing, mode: .dictation(label: "Dictation"))
        startSyntheticAudioFeed()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func buildControlWindow() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 240),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "RecordingBar Neon — Interactive Demo"
        win.center()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let header = NSTextField(labelWithString: "Look at the top-centre of your screen (hover bar for Elapsed Timer)")
        header.font = .systemFont(ofSize: 12, weight: .medium)
        header.textColor = .secondaryLabelColor
        stack.addArrangedSubview(header)

        let row1 = makeRow([
            makeButton("Appear (Dictation)") { [weak self] in
                self?.syntheticSpeechActive = true
                self?.speechClock = 0
                self?.controller.setState(.appearing, mode: .dictation(label: "Dictation"))
            },
            makeButton("Command Mode") { [weak self] in
                self?.syntheticSpeechActive = true
                self?.speechClock = 0
                self?.controller.setState(.appearing, mode: .command(label: "Command"))
            },
            makeButton("Silence") { [weak self] in
                self?.syntheticSpeechActive = false
                self?.controller.setState(.listening)
            }
        ])

        let row2 = makeRow([
            makeButton("Speak Loop") { [weak self] in
                self?.syntheticSpeechActive = true
                self?.controller.setState(.listening)
            },
            makeButton("Paused") { [weak self] in
                self?.syntheticSpeechActive = false
                self?.controller.setState(.paused)
            },
            makeButton("Processing") { [weak self] in
                self?.syntheticSpeechActive = false
                self?.controller.setState(.processing(label: "Transcribing"))
            }
        ])

        let row3 = makeRow([
            makeButton("Done") { [weak self] in
                self?.syntheticSpeechActive = false
                self?.controller.setState(.done(label: "Inserted"))
            },
            makeButton("Error") { [weak self] in
                self?.syntheticSpeechActive = false
                self?.controller.setState(.error(message: "No speech"))
            },
            makeButton("Cancelled") { [weak self] in
                self?.syntheticSpeechActive = false
                self?.controller.setState(.cancelled)
            },
            makeButton("Dismiss") { [weak self] in
                self?.syntheticSpeechActive = false
                self?.controller.setState(.dismissing)
            }
        ])

        let row4 = makeRow([
            makeButton("Toggle Light/Dark") { [weak self] in
                guard let self else { return }
                var app = self.controller.model.appearance
                app.colorScheme = (app.colorScheme == .dark) ? .light : .dark
                self.controller.barView.appearanceOverride = app
            },
            makeButton("Toggle Reduce Motion") { [weak self] in
                guard let self else { return }
                var app = self.controller.model.appearance
                app.reduceMotion.toggle()
                self.controller.barView.appearanceOverride = app
            },
            makeButton("Top / Bottom Edge") { [weak self] in
                guard let self else { return }
                self.controller.placementEdge = (self.controller.placementEdge == .topCenter) ? .bottomCenter : .topCenter
            }
        ])

        [row1, row2, row3, row4].forEach { stack.addArrangedSubview($0) }

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        win.contentView = content
        win.makeKeyAndOrderFront(nil)
        self.panel = win
    }

    private func startSyntheticAudioFeed() {
        speechTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.speechClock += 1.0 / 30.0
                if self.syntheticSpeechActive && self.controller.model.state.isActiveCapture {
                    let level = SyntheticSpeech.level(
                        at: self.speechClock.truncatingRemainder(dividingBy: 11.2),
                        syllables: SyntheticSpeech.heroSpeechSyllables
                    )
                    self.controller.setAudioLevel(Float(level))
                }
            }
        }
    }

    private func makeRow(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.spacing = 8
        row.distribution = .fillEqually
        return row
    }

    private func makeButton(_ title: String, action: @escaping () -> Void) -> NSButton {
        let btn = ActionButton(title: title, handler: action)
        btn.bezelStyle = .rounded
        return btn
    }

    private final class ActionButton: NSButton {
        private let handler: () -> Void
        init(title: String, handler: @escaping () -> Void) {
            self.handler = handler
            super.init(frame: .zero)
            self.title = title
            self.target = self
            self.action = #selector(fire)
        }
        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
        @objc private func fire() { handler() }
    }
}
