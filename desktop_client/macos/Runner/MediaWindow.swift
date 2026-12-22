import AVFoundation
import AVKit
import Cocoa

final class MediaWindow: NSWindow, NSWindowDelegate {
  private let playback = AVPlayerView()
  private let player = AVPlayer()
  private var completion: (() -> Void)?
  private var statusObserver: NSKeyValueObservation?
  private var sizeObserver: NSKeyValueObservation?
  private var source: URL!
  private var english = false
  private var canTranscode = false
  private var requiresHLS = false
  private var streamingVariant = false
  private var durationMS = 0
  private var originalHeight = 0
  private var height = 0
  private var resume: (time: CMTime, rate: Float)?
  // 影院协同：只上报，不持有令牌。没有会话时不会装任何观察者。
  private var cinemaSession: String?
  private var onProgress: ((_ time: Double, _ duration: Double, _ completed: Bool, _ playing: Bool, _ closed: Bool) -> Void)?
  private var progressObserver: Any?
  private var progressStatusObserver: NSKeyValueObservation?
  private var ended = false
  private let stateLabel = NSTextField(labelWithString: "")
  private let stateIcon = NSImageView()
  private let spinner = NSProgressIndicator()
  private var transportObserver: NSKeyValueObservation?
  private var seekButtons: [NSButton] = []
  private let quality = NSPopUpButton(frame: .zero, pullsDown: false)
  private let heights = [1440, 1080, 720, 480, 360, 240]
  private var qualityOptions: [Int] {
    if requiresHLS { return heights.filter { $0 <= max(originalHeight, 240) } }
    return [0] + heights.filter { $0 < originalHeight }
  }

  func play(_ url: URL, name: String, canTranscode: Bool, english: Bool,
            durationMS: Int?, shortSide: Int?,
            startSeconds: Double = 0,
            cinemaSession: String? = nil,
            onProgress: ((_ time: Double, _ duration: Double, _ completed: Bool, _ playing: Bool, _ closed: Bool) -> Void)? = nil,
            onClose: @escaping () -> Void) {
    source = url
    self.canTranscode = canTranscode
    self.english = english
    self.cinemaSession = cinemaSession
    self.onProgress = onProgress
    ended = false
    if startSeconds.isFinite && startSeconds > 0 {
      // Must be set before load: playlistURL() puts the offset into the HLS
      // playlist request, and ready() seeks the direct-file player to it.
      resume = (CMTime(seconds: startSeconds, preferredTimescale: 600), 1.0)
    }
    installProgressObservers()
    completion = onClose
    isReleasedWhenClosed = false
    delegate = self
    title = name
    miniwindowTitle = name
    appearance = NSAppearance(named: .darkAqua)
    titlebarAppearsTransparent = true
    titlebarSeparatorStyle = .none
    minSize = NSSize(width: 480, height: 270)
    collectionBehavior = [.fullScreenPrimary]
    backgroundColor = NSColor(srgbRed: 0.064, green: 0.076, blue: 0.098, alpha: 1)
    contentView = playback
    playback.controlsStyle = .floating
    playback.showsFullScreenToggleButton = true
    playback.player = player
    playback.allowsPictureInPicturePlayback = true
    installTransport(name: name)
    if canTranscode, let durationMS, let shortSide {
      // The original Matroska file is not a playable AVPlayer fallback.
      requiresHLS = true
      self.durationMS = durationMS
      originalHeight = shortSide
      height = qualityOptions.first { $0 <= 480 } ?? 240
      if qualityOptions.count > 1 { installQualityControl() }
      load(playlistURL(), variant: true)
    } else {
      load(url, variant: false)
    }
    center()
    makeKeyAndOrderFront(nil)
    player.play()
  }

  private func installTransport(name: String) {
    let accessory = NSTitlebarAccessoryViewController()
    accessory.layoutAttribute = .right
    let strip = NSView(frame: NSRect(x: 0, y: 0, width: 170, height: 26))
    let badge = NSView(frame: NSRect(x: 0, y: 2, width: 96, height: 22))
    badge.wantsLayer = true
    badge.layer?.cornerRadius = 11
    badge.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor
    stateIcon.frame = NSRect(x: 8, y: 4, width: 15, height: 14)
    stateLabel.frame = NSRect(x: 27, y: 3, width: 66, height: 16)
    stateLabel.font = .systemFont(ofSize: 11, weight: .medium)
    stateLabel.textColor = .labelColor
    badge.addSubview(stateIcon)
    badge.addSubview(stateLabel)
    strip.addSubview(badge)
    for (i, symbol) in ["gobackward.10", "goforward.10"].enumerated() {
      let hint = i == 0 ? (english ? "Back 10 seconds" : "后退 10 秒")
                        : (english ? "Forward 10 seconds" : "前进 10 秒")
      let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: hint)!,
                            target: self, action: #selector(skip(_:)))
      button.frame = NSRect(x: 102 + CGFloat(i) * 32, y: 0, width: 30, height: 26)
      button.isBordered = false
      button.tag = i == 0 ? -10 : 10
      button.toolTip = hint
      strip.addSubview(button)
      seekButtons.append(button)
    }
    accessory.view = strip
    addTitlebarAccessoryViewController(accessory)

    if let overlay = playback.contentOverlayView {
      let ext = (name as NSString).pathExtension.lowercased()
      if ["mp3", "wav", "flac", "aac", "ogg", "m4a", "aiff"].contains(ext) {
        setContentSize(NSSize(width: 580, height: 320))
        let art = NSView(frame: overlay.bounds)
        art.autoresizingMask = [.width, .height]
        let gradient = CAGradientLayer()
        gradient.colors = [NSColor(srgbRed: 0.12, green: 0.26, blue: 0.33, alpha: 1).cgColor,
                           NSColor(srgbRed: 0.07, green: 0.08, blue: 0.16, alpha: 1).cgColor]
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        art.layer = gradient
        art.wantsLayer = true
        overlay.addSubview(art)
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 44, weight: .medium)
        icon.contentTintColor = .systemMint
        let track = NSTextField(labelWithString: (name as NSString).deletingPathExtension)
        track.font = .systemFont(ofSize: 19, weight: .semibold)
        track.lineBreakMode = .byTruncatingMiddle
        let stack = NSStackView(views: [icon, track])
        stack.orientation = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        art.addSubview(stack)
        NSLayoutConstraint.activate([
          stack.centerXAnchor.constraint(equalTo: art.centerXAnchor),
          stack.centerYAnchor.constraint(equalTo: art.centerYAnchor, constant: -24),
          stack.widthAnchor.constraint(lessThanOrEqualTo: art.widthAnchor, constant: -56)
        ])
      }
      spinner.style = .spinning
      spinner.isDisplayedWhenStopped = false
      spinner.translatesAutoresizingMaskIntoConstraints = false
      overlay.addSubview(spinner)
      NSLayoutConstraint.activate([
        spinner.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
        spinner.centerYAnchor.constraint(equalTo: overlay.centerYAnchor)
      ])
    }
    transportObserver = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
      DispatchQueue.main.async { self?.refreshTransport() }
    }
  }

  private func refreshTransport() {
    let ready = player.currentItem?.status == .readyToPlay
    let waiting = !ready || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
    let playing = player.timeControlStatus == .playing
    seekButtons.forEach { $0.isEnabled = ready }
    stateLabel.stringValue = waiting ? (english ? "Buffering" : "缓冲中")
      : playing ? (english ? "Streaming" : "流式播放") : (english ? "Paused" : "已暂停")
    stateIcon.image = NSImage(systemSymbolName: waiting ? "hourglass" : playing ? "waveform" : "pause.fill",
                              accessibilityDescription: nil)
    stateIcon.contentTintColor = waiting ? .systemOrange : playing ? .systemMint : .secondaryLabelColor
    if waiting { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
  }

  @objc private func skip(_ sender: NSButton) {
    guard let item = player.currentItem, item.status == .readyToPlay else { return }
    let seconds = item.currentTime().seconds + Double(sender.tag)
    guard seconds.isFinite, item.duration.seconds.isFinite else { return }
    player.seek(to: CMTime(seconds: max(0, min(seconds, item.duration.seconds)), preferredTimescale: 600))
  }

  func restorePlayer() {
    NSApp.activate(ignoringOtherApps: true)
    if isMiniaturized { deminiaturize(nil) }
    makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    reportProgress(playing: false, closing: true)
    transportObserver = nil
    spinner.stopAnimation(nil)
    removeProgressObservers()
    statusObserver = nil
    sizeObserver = nil
    NotificationCenter.default.removeObserver(self, name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
    player.pause()
    player.replaceCurrentItem(with: nil)
    playback.player = nil
    let finish = completion
    completion = nil
    finish?()
  }

  private func load(_ url: URL, variant: Bool) {
    statusObserver = nil
    sizeObserver = nil
    streamingVariant = variant
    ended = false
    let item = AVPlayerItem(url: url)
    if variant { item.preferredForwardBufferDuration = 8 }
    NotificationCenter.default.removeObserver(self, name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(failedToFinish(_:)),
                                           name: .AVPlayerItemFailedToPlayToEndTime, object: item)
    if cinemaSession != nil {
      // Only observe seeks when a cinema session is reporting; without one the
      // window behaves exactly as before.
      NotificationCenter.default.removeObserver(self, name: .AVPlayerItemTimeJumped, object: nil)
      NotificationCenter.default.addObserver(self, selector: #selector(timeJumped(_:)),
                                             name: .AVPlayerItemTimeJumped, object: item)
    }
    player.replaceCurrentItem(with: item)
    refreshTransport()
    statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
      DispatchQueue.main.async {
        guard let self, self.player.currentItem === item else { return }
        switch item.status {
        case .readyToPlay: self.ready(item)
        case .failed: self.failed(item)
        default: break
        }
      }
    }
  }

  private func ready(_ item: AVPlayerItem) {
    refreshTransport()
    if originalHeight == 0 && !streamingVariant {
      // presentationSize may arrive after .readyToPlay. Capture the original
      // once, before a video composition changes the output dimensions.
      sizeObserver = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
        DispatchQueue.main.async {
          guard let self, self.player.currentItem === item, self.originalHeight == 0 else { return }
          let size = item.presentationSize
          let shortSide = min(size.width, size.height)
          guard shortSide.isFinite && shortSide > 0 else { return }
          self.originalHeight = Int(shortSide.rounded())
          self.sizeObserver = nil
          let seconds = item.duration.seconds
          if seconds.isFinite && seconds > 0 && seconds <= 604800 {
            self.durationMS = Int((seconds * 1000).rounded())
          }
          self.canTranscode = self.canTranscode && self.durationMS > 0
          if self.originalHeight > 240 { self.installQualityControl() }
        }
      }
    }
    guard let point = resume else { return }
    if !streamingVariant && height > 0 { applyScale(to: item) }
    item.seek(to: point.time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
      DispatchQueue.main.async {
        guard let self, self.player.currentItem === item else { return }
        self.resume = nil
        if point.rate != 0 { self.player.rate = point.rate }
        // The saved position is now applied; report it instead of the
        // transient time the item had while the seek was in flight.
        self.reportProgress()
      }
    }
  }

  // MARK: - Cinema progress reporting

  private func installProgressObservers() {
    guard progressObserver == nil,
          let session = cinemaSession, !session.isEmpty,
          onProgress != nil else { return }
    let interval = CMTime(seconds: 5, preferredTimescale: 600)
    progressObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
      self?.reportProgress()
    }
    progressStatusObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
      DispatchQueue.main.async {
        self?.reportProgress(playing: player.timeControlStatus == .playing)
      }
    }
    NotificationCenter.default.addObserver(self, selector: #selector(didPlayToEnd(_:)),
                                           name: .AVPlayerItemDidPlayToEndTime, object: nil)
  }

  private func removeProgressObservers() {
    if let progressObserver { player.removeTimeObserver(progressObserver) }
    progressObserver = nil
    progressStatusObserver = nil
    NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: nil)
    NotificationCenter.default.removeObserver(self, name: .AVPlayerItemTimeJumped, object: nil)
  }

  private func reportProgress(completed: Bool = false, playing: Bool? = nil, closing: Bool = false) {
    guard let onProgress, let session = cinemaSession, !session.isEmpty else { return }
    // A pending resume seek (initial start with a saved position, or a quality
    // switch) means the item clock still holds the old/zero position. Don't
    // report that transient time, except for the final close update.
    if resume != nil && !closing { return }
    let item = player.currentItem
    let pendingResume = resume?.time.seconds
    var time = item?.currentTime().seconds ?? .nan
    if closing, let pendingResume, pendingResume.isFinite { time = pendingResume }
    guard time.isFinite, time >= 0 else { return }
    let itemDuration = item?.duration.seconds ?? .nan
    let duration = (itemDuration.isFinite && itemDuration > 0)
      ? itemDuration : Double(durationMS) / 1000.0
    guard duration.isFinite, duration > 0 else { return }
    let clamped = min(max(time, 0), duration)
    let isPlaying = closing ? false : (playing ?? (player.timeControlStatus == .playing))
    onProgress(clamped, duration, completed || ended, isPlaying, closing)
  }

  @objc private func didPlayToEnd(_ notification: Notification) {
    guard let item = notification.object as? AVPlayerItem,
          item === player.currentItem else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.player.currentItem === item else { return }
      self.ended = true
      self.reportProgress(completed: true, playing: false)
    }
  }

  @objc private func timeJumped(_ notification: Notification) {
    guard let item = notification.object as? AVPlayerItem,
          item === player.currentItem else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.player.currentItem === item else { return }
      // Seeking away from the end (e.g. replaying a finished film) means the
      // next report is a normal in-progress position again.
      let now = item.currentTime().seconds
      let total = item.duration.seconds
      if self.ended, now.isFinite, total.isFinite, total > 0, now < total - 1 {
        self.ended = false
      }
      self.reportProgress(completed: self.ended)
    }
  }

  private func installQualityControl() {
    let accessory = NSTitlebarAccessoryViewController()
    accessory.layoutAttribute = .right
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 148, height: 24))
    quality.frame = NSRect(x: 0, y: 0, width: 140, height: 23)
    quality.bezelStyle = .recessed
    quality.controlSize = .small
    quality.font = .systemFont(ofSize: 12)
    quality.target = self
    quality.action = #selector(selectQuality(_:))
    quality.setAccessibilityLabel(english ? "Quality" : "清晰度")
    container.addSubview(quality)
    accessory.view = container
    addTitlebarAccessoryViewController(accessory)
    refreshMenu()
  }

  private func refreshMenu() {
    quality.removeAllItems()
    let title = english ? "Quality" : "清晰度"
    quality.toolTip = canTranscode ? title : (english
      ? "Local output resolution. The original file is streamed."
      : "本机调整输出分辨率，网络仍传输原画。")
    let menu = NSMenu(title: title)
    menu.autoenablesItems = false
    menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
    let original = english ? "Original" : "原画"
    let local = english ? "Local" : "本机"
    for value in qualityOptions {
      let label = value == 0 ? "\(original) · \(originalHeight)p"
        : (canTranscode ? "\(value)p" : "\(value)p · \(local)")
      quality.addItem(withTitle: label)
      quality.lastItem?.tag = value
      let entry = menu.addItem(withTitle: label, action: #selector(selectQuality(_:)), keyEquivalent: "")
      entry.tag = value
      entry.target = self
      entry.state = height == value ? .on : .off
    }
    quality.selectItem(withTag: height)
    playback.actionPopUpButtonMenu = menu
  }

  private func playlistURL() -> URL {
    let path = source.appendingPathComponent("\(height)/\(durationMS)/index.m3u8")
    guard let seconds = resume?.time.seconds, seconds.isFinite && seconds > 0,
          var components = URLComponents(url: path, resolvingAgainstBaseURL: false) else { return path }
    // Buffer around the playhead rather than the beginning after a quality change.
    let start = Int(min(seconds * 1000, Double(durationMS)))
    components.queryItems = [URLQueryItem(name: "start", value: String(start))]
    return components.url ?? path
  }

  @objc private func selectQuality(_ sender: AnyObject) {
    guard let value = (sender as? NSPopUpButton)?.selectedItem?.tag ?? (sender as? NSMenuItem)?.tag,
          value != height, let item = player.currentItem else { return }
    height = value
    refreshMenu()
    let time = item.currentTime()
    if canTranscode {
      if resume == nil { resume = (time.isNumeric ? time : .zero, player.rate) }
      player.pause()
      if height > 0 {
        load(playlistURL(), variant: true)
      } else {
        load(source, variant: false)
      }
    } else {
      applyScale(to: item)
      // Changing the composition can jump to the previous keyframe.
      if time.isNumeric { item.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { _ in } }
    }
  }

  private func applyScale(to item: AVPlayerItem) {
    if height == 0 {
      item.videoComposition = nil
      return
    }
    let composition = AVMutableVideoComposition(propertiesOf: item.asset)
    let edge = min(composition.renderSize.width, composition.renderSize.height)
    guard edge > CGFloat(height), !composition.instructions.isEmpty,
          composition.frameDuration.isNumeric, composition.frameDuration.seconds > 0 else {
      height = 0
      refreshMenu()
      return
    }
    composition.renderScale = Float(CGFloat(height) / edge)
    item.videoComposition = composition
  }

  @objc private func failedToFinish(_ notification: Notification) {
    guard let item = notification.object as? AVPlayerItem else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.player.currentItem === item else { return }
      self.failed(item)
    }
  }

  private func failed(_ item: AVPlayerItem) {
    // A missing encoder or expired upstream stream must not strand the viewer.
    if streamingVariant && !requiresHLS {
      let time = item.currentTime()
      if resume == nil { resume = (time.isNumeric ? time : .zero, player.rate) }
      canTranscode = false
      refreshMenu()
      load(source, variant: false)
      return
    }
    guard attachedSheet == nil else { return }
    let alert = NSAlert()
    alert.messageText = english ? "Cannot play this file" : "无法播放此文件"
    alert.informativeText = item.error?.localizedDescription ?? (english
      ? "Check your network connection and media format." : "请检查网络连接和媒体格式。")
    alert.beginSheetModal(for: self) { _ in self.close() }
  }
}
