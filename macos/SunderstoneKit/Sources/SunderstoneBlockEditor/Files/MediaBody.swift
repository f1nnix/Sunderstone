// Films and sound, played by the system.

#if canImport(UIKit)
import SunderstoneBlocks
import AVKit
import UIKit

/// A picture of the film with a button on it; the system's own player,
/// with its full screen, comes when it's pressed.
final class VideoBody: UIView, FileBody {
    private let ref: FileReference
    private let facts: FileFacts
    private let poster = UIImageView()
    private let play = UIButton(type: .custom)
    private var player: AVPlayerViewController?
    private var watching: NSKeyValueObservation?
    private var asked = false
    /// Where it was when it went off the screen.
    private var left: Double?

    init(_ ref: FileReference, _ facts: FileFacts, _ style: EditorStyle) {
        self.ref = ref
        self.facts = facts
        super.init(frame: .zero)
        poster.contentMode = .scaleAspectFit
        play.setImage(UIImage(systemName: "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .medium)), for: .normal)
        play.tintColor = .white
        play.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        play.layer.cornerRadius = 30
        play.accessibilityLabel = tr("Смотреть")
        play.addAction(UIAction { [weak self] _ in self?.start() }, for: .touchUpInside)
        addSubview(poster)
        addSubview(play)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(start)))
    }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) { backgroundColor = .black }

    override func layoutSubviews() {
        poster.frame = bounds
        play.frame = CGRect(x: bounds.midX - 30, y: bounds.midY - 30, width: 60, height: 60)
        player?.view.frame = bounds
    }

    func wake() {
        guard !asked else { return }
        asked = true
        let url = facts.url
        // The very first frame is often black.
        let at = CMTime(seconds: ref.start ?? min(1, (facts.seconds ?? 2) / 3), preferredTimescale: 600)
        Task { [weak self] in
            guard let image = await Self.frame(url, at), let self else { return }
            poster.image = UIImage(cgImage: image)
            poster.alpha = 0
            Motion.fade { self.poster.alpha = 1 }
        }
    }

    private nonisolated static func frame(_ url: URL, _ at: CMTime) async -> CGImage? {
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 1400, height: 1400)
        return try? await g.image(at: at).image
    }

    @objc private func start() {
        guard player == nil, let c = controller else { return }
        Sound.on()
        let p = AVPlayerViewController(), film = AVPlayer(url: facts.url)
        p.player = film
        p.view.frame = bounds
        p.view.backgroundColor = .black
        c.addChild(p)
        addSubview(p.view)
        p.didMove(toParent: c)
        player = p
        if let s = left ?? ref.start { film.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        watching = film.observe(\.timeControlStatus) { [weak self] film, _ in
            let plays = film.timeControlStatus == .playing
            DispatchQueue.main.async { if plays { FileHost.playing = self } }
        }
        p.view.alpha = 0
        Motion.fade { p.view.alpha = 1 }
        play.isHidden = true
        film.play()
    }

    func pause() { player?.player?.pause() }
    func sleep() { pause() }

    override func willMove(toWindow w: UIWindow?) {
        super.willMove(toWindow: w)
        guard w == nil, let p = player, p.presentedViewController == nil else { return }
        // The block is gone, and its player with it.
        pause()
        left = p.player?.currentTime().seconds
        p.willMove(toParent: nil)
        p.view.removeFromSuperview()
        p.removeFromParent()
        player = nil
        watching = nil
        play.isHidden = false
    }
}

enum Sound {
    /// Heard with the phone's switch on silent, too: it was asked for.
    @MainActor static func on() {
        #if !targetEnvironment(macCatalyst)
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    static func time(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "–:––" }
        let n = Int(s.rounded(.down))
        return n >= 3600 ? String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60) : String(format: "%d:%02d", n / 60, n % 60)
    }
}

/// A button, a line to go along and the time.
final class AudioBody: UIView, FileBody {
    private let ref: FileReference
    private let facts: FileFacts
    private let button = FileButton("play.fill", tr("Слушать"))
    private let slider = UISlider()
    private let now = UILabel(), all = UILabel()
    private var player: AVPlayer?
    private var ticks: Any?
    private var ends: (any NSObjectProtocol)?
    private var length: Double?
    private var isSeeking = false
    private var style: EditorStyle

    init(_ ref: FileReference, _ facts: FileFacts, _ style: EditorStyle) {
        self.ref = ref
        self.facts = facts
        self.style = style
        length = facts.seconds
        super.init(frame: .zero)
        all.textAlignment = .right
        now.text = Sound.time(ref.start ?? 0)
        all.text = Sound.time(length ?? .nan)
        // In this order: the Mac's own slider takes no picture.
        slider.preferredBehavioralStyle = .pad
        slider.setThumbImage(Self.dot, for: .normal)
        slider.addAction(UIAction { [weak self] _ in self?.slid() }, for: .valueChanged)
        slider.addAction(UIAction { [weak self] _ in self?.isSeeking = false }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        slider.accessibilityLabel = tr("Место в записи")
        button.addAction(UIAction { [weak self] _ in self?.toggle() }, for: .touchUpInside)
        for v in [button, slider, now, all] as [UIView] { addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    private static let dot = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12)).image { $0.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: 12, height: 12)) }.withRenderingMode(.alwaysTemplate)

    func colors(_ s: EditorStyle) {
        button.colors(s)
        button.tintColor = s.accent
        slider.minimumTrackTintColor = s.accent
        slider.maximumTrackTintColor = s.line
        slider.thumbTintColor = s.accent
        style = s
        for l in [now, all] { (l.font, l.textColor) = (s.digits, s.dim) }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        let h = bounds.height, w = bounds.width
        button.frame = FileButton.place(8, h)
        let time = style.scaled(54)
        now.frame = CGRect(x: 44, y: 0, width: time - 2, height: h)
        all.frame = CGRect(x: w - 12 - time, y: 0, width: time, height: h)
        slider.frame = CGRect(x: 44 + time, y: (h - 30) / 2, width: max(20, w - 64 - 2 * time), height: 30)
    }

    /// Its length isn't in every header.
    func wake() {
        guard length == nil else { return }
        length = 0
        let a = AVURLAsset(url: facts.url)
        Task { [weak self] in
            guard let d = try? await a.load(.duration), let self else { return }
            length = d.seconds
            all.text = Sound.time(d.seconds)
        }
    }

    var isBusy: Bool { player?.timeControlStatus == .playing }
    func pause() {
        player?.pause()
        show()
    }

    private func make() -> AVPlayer {
        if let player { return player }
        let p = AVPlayer(url: facts.url)
        player = p
        if let s = ref.start { p.seek(to: CMTime(seconds: s, preferredTimescale: 600)) }
        ticks = p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { [weak self] t in MainActor.assumeIsolated { self?.tick(t.seconds) } }
        ends = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: p.currentItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.player?.seek(to: .zero)
                self?.pause()
                self?.tick(0)
            }
        }
        return p
    }

    private func toggle() {
        if isBusy { return pause() }
        Sound.on()
        FileHost.playing = self
        make().rate = FileHost.options.speed
        show()
    }

    private func show() {
        let on = player.map { $0.rate > 0 } ?? false
        button.set(on ? "pause.fill" : "play.fill")
        button.accessibilityLabel = on ? tr("Пауза") : tr("Слушать")
    }

    private func tick(_ s: Double) {
        now.text = Sound.time(s)
        if !isSeeking, let length, length > 0 { slider.value = Float(s / length) }
        if player?.rate == 0 { show() }
    }

    private func slid() {
        isSeeking = slider.isTracking
        guard let length, length > 0 else { return }
        let s = Double(slider.value) * length
        now.text = Sound.time(s)
        make().seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func menu() -> [UIMenuElement] {
        [UIMenu(title: tr("Скорость"), image: UIImage(systemName: "gauge.with.needle"), children: [0.75, 1, 1.25, 1.5, 1.75, 2].map { (v: Float) in
            UIAction(title: "\(v.formatted(.number.locale(Language.locale)))×", state: FileHost.options.speed == v ? .on : .off) { [weak self] _ in
                FileHost.options.speed = v
                if self?.isBusy == true { self?.player?.rate = v }
            }
        })]
    }

    isolated deinit {
        if let ticks { player?.removeTimeObserver(ticks) }
        if let ends { NotificationCenter.default.removeObserver(ends) }
        player?.pause()
    }
}
#endif
