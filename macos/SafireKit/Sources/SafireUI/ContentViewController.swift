// The content area: the note (or the planner), empty states, notices and
// the Quick Open / Command Palette panel.

public import AppKit
import SafireCore
public import SafireEditor
import SwiftUI

@MainActor
public final class ContentViewController: NSViewController {
    public let editor = EditorController()
    weak var workspace: MainWindowController?
    let notices = NSStackView()
    /// The card everything below is shown in (WindowLayout.swift).
    let surface = SurfaceView()
    /// The card's inside: the note, the planner, notices, empty states.
    var stage: NSView { surface.content }
    var noticeViews: [(String, NSView, Timer)] = []
    var emptyState: NSView?
    var switcher: SwitcherView?
    public var plannerView: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let plannerView {
                plannerView.isHidden = true
                plannerView.frame = stage.bounds
                plannerView.autoresizingMask = [.width, .height]
                stage.addSubview(plannerView, positioned: .above, relativeTo: editor.view)
            }
        }
    }
    public var onPlannerShown: ((Bool) -> Void)?

    public override func loadView() {
        // Transparent around the card, so the window's backdrop shows.
        let outer = NSView()
        surface.translatesAutoresizingMaskIntoConstraints = false
        outer.addSubview(surface)
        let m = SurfaceView.margin
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: outer.leadingAnchor, constant: m),
            surface.trailingAnchor.constraint(equalTo: outer.trailingAnchor, constant: -m),
            surface.topAnchor.constraint(equalTo: outer.topAnchor, constant: m),
            surface.bottomAnchor.constraint(equalTo: outer.bottomAnchor, constant: -m),
        ])
        let root = stage
        addChild(editor)
        editor.view.frame = root.bounds
        editor.view.autoresizingMask = [.width, .height]
        root.addSubview(editor.view)
        notices.orientation = .vertical
        notices.alignment = .centerX
        notices.spacing = 6
        notices.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(notices)
        NSLayoutConstraint.activate([
            notices.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            notices.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -22),
            notices.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
        ])
        view = outer
    }

    // MARK: - Planner

    public var isShowingPlanner: Bool { plannerView.map { !$0.isHidden } ?? false }

    public func showPlanner(_ show: Bool) {
        guard let plannerView, show != isShowingPlanner else { return }
        if show {
            closeSwitcher()
            editor.saveNow()
        }
        plannerView.isHidden = !show
        editor.view.isHidden = show
        onPlannerShown?(show)
        AppServices.shared.pluginsStateChanged()
        if !show { view.window?.makeFirstResponder(editor.textView) }
    }

    // MARK: - Empty states

    public func updateEmptyState(hasVault: Bool, hasNote: Bool) {
        emptyState?.removeFromSuperview()
        emptyState = nil
        editor.view.isHidden = !hasNote || isShowingPlanner
        guard !hasNote else { return }
        let host = NSHostingView(rootView: EmptyStateView(hasVault: hasVault))
        // It fills the content area; it must not size the window.
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(host, positioned: .below, relativeTo: notices)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            host.topAnchor.constraint(equalTo: stage.safeAreaLayoutGuide.topAnchor),
            host.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
        ])
        emptyState = host
    }

    // MARK: - Notices

    /// A short message at the bottom: at most three, an identical one moves
    /// to the end with a fresh timeout.
    public func notice(_ text: String, timeout: TimeInterval = 4) {
        if let i = noticeViews.firstIndex(where: { $0.0 == text }) {
            noticeViews[i].2.invalidate()
            noticeViews[i].1.removeFromSuperview()
            noticeViews.remove(at: i)
        }
        if noticeViews.count >= 3 {
            let old = noticeViews.removeFirst()
            old.2.invalidate()
            old.1.removeFromSuperview()
        }
        // A glass capsule, like the system's own transient messages.
        let capsule = NSGlassEffectView()
        capsule.cornerRadius = 16
        let content = NSView()
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .preferredFont(forTextStyle: .body)
        label.alignment = .center
        // As wide as the text, wrapping at the notices' width.
        label.preferredMaxLayoutWidth = 460 - 32
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        capsule.setContentHuggingPriority(.defaultLow, for: .horizontal)
        capsule.setContentHuggingPriority(.defaultLow, for: .vertical)
        label.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
        ])
        capsule.setFittingContent(content)
        notices.addArrangedSubview(capsule)
        let timer = Timer.scheduledTimer(timeInterval: min(max(timeout, 0.5), 60), target: self, selector: #selector(noticeExpired(_:)),
                                         userInfo: capsule, repeats: false)
        noticeViews.append((text, capsule, timer))
        NSAccessibility.post(element: capsule, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    @objc func noticeExpired(_ timer: Timer) {
        guard let capsule = timer.userInfo as? NSView else { return }
        capsule.removeFromSuperview()
        noticeViews.removeAll { $0.1 === capsule }
    }

    // MARK: - Switcher

    public func showSwitcher(_ kind: SwitcherView.Kind) {
        if let s = switcher, s.kind.sameKind(as: kind) {
            closeSwitcher()
            return
        }
        closeSwitcher()
        if case .notes = kind {} else if case .commands = kind {} else { showPlanner(false) }
        let s = SwitcherView(kind: kind, workspace: workspace)
        s.onClose = { [weak self] in self?.closeSwitcher() }
        s.frame = stage.bounds
        s.autoresizingMask = [.width, .height]
        stage.addSubview(s)
        switcher = s
        s.focus()
    }

    public func closeSwitcher() {
        guard let s = switcher else { return }
        switcher = nil
        s.cancel()
        s.removeFromSuperview()
        if isShowingPlanner {
            view.window?.makeFirstResponder(plannerView)
        } else {
            view.window?.makeFirstResponder(editor.textView)
        }
    }
}

/// The system's empty state: no vault yet, or no note open.
struct EmptyStateView: View {
    var hasVault: Bool

    var body: some View {
        if hasVault {
            ContentUnavailableView {
                Label("No Note Selected", systemImage: "doc.text")
            } description: {
                Text("Choose a note in the sidebar, or press ⌘N to start a new one.")
            }
        } else {
            ContentUnavailableView {
                Label("No Vault", systemImage: "folder")
            } description: {
                Text("Open a folder of Markdown notes to use it as your vault.")
            } actions: {
                Button("Open Folder…") {
                    NSApp.sendAction(#selector((any AppActions).openFolder(_:)), to: nil, from: nil)
                }
            }
        }
    }
}
