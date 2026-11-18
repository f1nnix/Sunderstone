#if os(macOS)
// The content area: the bar with the note's name or its tabs (NoteBar),
// and the card under it with the note (or the planner), empty states,
// notices and the Quick Open / Command Palette panel. Each tab has its own
// editor; the chosen one shows, the others wait hidden in the card, so a
// switch is instant and every tab keeps its place, selection and undo.

public import AppKit
import KonijnCore
import KonijnDesign
public import KonijnEditor
import SwiftUI

@MainActor
public final class ContentViewController: NSViewController {
    /// The chosen tab's editor.
    public private(set) var editor = EditorController()
    weak var workspace: MainWindowController?
    /// The note's name, or the tabs, over the card.
    let bar = NoteBar()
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
        bar.translatesAutoresizingMaskIntoConstraints = false
        outer.addSubview(bar)
        let m = SurfaceView.margin
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: outer.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: outer.trailingAnchor),
            bar.topAnchor.constraint(equalTo: outer.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: NoteBar.height),
            surface.leadingAnchor.constraint(equalTo: outer.leadingAnchor, constant: m),
            surface.trailingAnchor.constraint(equalTo: outer.trailingAnchor, constant: -m),
            // The card starts under the title strip, where the bar is.
            surface.topAnchor.constraint(equalTo: outer.topAnchor, constant: NoteBar.height),
            surface.bottomAnchor.constraint(equalTo: outer.bottomAnchor, constant: -m),
        ])
        // The tabs' corners are the card's.
        bar.tabRadius = surface.cornerRadius
        surface.onRadiusChange = { [weak self] r in self?.bar.tabRadius = r }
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

    // MARK: - Tabs' editors

    /// A tab's new editor, hidden in the card under the others.
    func adopt(_ e: EditorController) {
        addChild(e)
        e.view.frame = stage.bounds
        e.view.autoresizingMask = [.width, .height]
        e.view.isHidden = true
        stage.addSubview(e.view, positioned: .below, relativeTo: nil)
    }

    /// Show `e` (a tab was chosen): the other editor hides, nothing reloads.
    func activate(_ e: EditorController) {
        guard e !== editor else { return }
        let old = editor
        editor = e
        e.view.isHidden = isShowingPlanner
        old.view.isHidden = true
        if let emptyState {
            emptyState.removeFromSuperview()
            self.emptyState = nil
        }
    }

    /// A closed tab's editor goes.
    func discard(_ e: EditorController) {
        guard e !== editor else { return }
        e.view.removeFromSuperview()
        e.removeFromParent()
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
        editor.view.isHidden = show || emptyState != nil
        onPlannerShown?(show)
        workspace?.updateBar()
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
    /// A transient message at the bottom of the card (spec §2.1): at most
    /// three; the same text again moves to the end with a fresh timeout.
    public func notice(_ text: String, symbol: String? = nil, timeout: TimeInterval = 4) {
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
        let capsule = GlassCapsule(message: text, symbol: symbol, centered: symbol == nil, maxTextWidth: 460 - 28)
        notices.addArrangedSubview(capsule)
        stage.layoutSubtreeIfNeeded()
        capsule.appear()
        let timer = Timer.scheduledTimer(timeInterval: min(max(timeout, 0.5), 60), target: self, selector: #selector(noticeExpired(_:)),
                                         userInfo: capsule, repeats: false)
        noticeViews.append((text, capsule, timer))
        NSAccessibility.post(element: capsule, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    @objc func noticeExpired(_ timer: Timer) {
        guard let capsule = timer.userInfo as? GlassCapsule else { return }
        noticeViews.removeAll { $0.1 === capsule }
        capsule.disappear { [weak self] in
            capsule.removeFromSuperview()
            guard let self else { return }
            // The others close the gap smoothly (at once under Reduce Motion).
            if Animate.reduceMotion { return }
            Animate.run(Motion.collection, { self.stage.layoutSubtreeIfNeeded() })
        }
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
        s.present()
    }

    public func closeSwitcher() {
        guard let s = switcher else { return }
        switcher = nil
        s.cancel()
        s.dismiss { s.removeFromSuperview() }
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
#endif
