// The content area: the note (or the planner), empty states, notices and
// the Quick Open / Command Palette panel.

public import AppKit
import SafireCore
public import SafireEditor

@MainActor
public final class ContentViewController: NSViewController {
    public let editor = EditorController()
    weak var workspace: MainWindowController?
    let notices = NSStackView()
    var noticeViews: [(String, NSView, Timer)] = []
    var emptyState: NSView?
    var switcher: SwitcherView?
    public var plannerView: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let plannerView {
                plannerView.isHidden = true
                plannerView.frame = view.bounds
                plannerView.autoresizingMask = [.width, .height]
                view.addSubview(plannerView, positioned: .above, relativeTo: editor.view)
            }
        }
    }
    public var onPlannerShown: ((Bool) -> Void)?

    public override func loadView() {
        let root = NSView()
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
        view = root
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
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        if hasVault {
            let title = NSTextField(labelWithString: "No note open")
            title.font = .systemFont(ofSize: 15, weight: .medium)
            title.textColor = .secondaryLabelColor
            let hint = NSTextField(labelWithString: "⌘N new note · ⌘O open")
            hint.font = .systemFont(ofSize: 12)
            hint.textColor = .tertiaryLabelColor
            stack.addArrangedSubview(title)
            stack.addArrangedSubview(hint)
        } else {
            let button = NSButton(title: "Open a Folder…", target: nil, action: #selector((any AppActions).openFolder(_:)))
            button.bezelStyle = .push
            button.controlSize = .large
            stack.addArrangedSubview(button)
        }
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        emptyState = stack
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
        let capsule = NSVisualEffectView()
        capsule.material = .popover
        capsule.state = .active
        capsule.wantsLayer = true
        capsule.layer?.cornerRadius = 10
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 13)
        label.translatesAutoresizingMaskIntoConstraints = false
        capsule.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: capsule.leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: capsule.trailingAnchor, constant: -14),
            label.topAnchor.constraint(equalTo: capsule.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: capsule.bottomAnchor, constant: -8),
        ])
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
        s.frame = view.bounds
        s.autoresizingMask = [.width, .height]
        view.addSubview(s)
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
