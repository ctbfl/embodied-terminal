import AVKit

/// Native looping playback shared by the compact and expanded preview.
@MainActor
final class RemotePreviewVideoPlayback {
    let view = AVPlayerView()
    var onError: ((String) -> Void)?
    var onReady: (() -> Void)?

    private var player: AVPlayer?
    private var looper: AVPlayerLooper?
    private var asset: AVURLAsset?
    private var stream: RemoteVideoStream?
    private var task: Task<Void, Never>?
    private var itemObserver: NSKeyValueObservation?
    private var statusObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var token = UUID()

    init() {
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = true
        view.allowsPictureInPicturePlayback = false
    }

    func play(url: URL) {
        play(asset: AVURLAsset(url: url), stream: nil)
    }

    func pause() {
        player?.pause()
        stream?.setPaused(true)
    }

    func play(stream: RemoteVideoStream) {
        play(asset: stream.asset, stream: stream)
    }

    private func play(asset: AVURLAsset, stream: RemoteVideoStream?) {
        stop()
        self.asset = asset
        self.stream = stream
        let current = token
        task = Task { @MainActor [weak self] in
            do {
                let duration = try await asset.load(.duration)
                guard let self, self.token == current, !Task.isCancelled else { return }

                let item = AVPlayerItem(asset: asset)
                if stream != nil || !asset.url.isFileURL {
                    stream?.configureReadAhead(duration: duration.seconds)
                    self.playStreamingItem(item, stream: stream, token: current)
                } else {
                    self.playLocalItem(item, token: current)
                }
            } catch {
                guard let self, self.token == current, !Task.isCancelled else { return }
                self.onError?(error.localizedDescription)
            }
        }
    }

    private func playLocalItem(_ item: AVPlayerItem, token current: UUID) {
        let player = AVQueuePlayer()
        self.player = player
        view.player = player
        itemObserver = player.observe(\.currentItem, options: [.initial, .new]) { [weak self] player, _ in
            DispatchQueue.main.async {
                guard let self, self.token == current else { return }
                self.observe(player.currentItem, token: current)
            }
        }
        looper = AVPlayerLooper(player: player, templateItem: item)
        player.play()
    }

    private func playStreamingItem(_ item: AVPlayerItem, stream: RemoteVideoStream?, token current: UUID) {
        item.preferredForwardBufferDuration = 3
        // A single item avoids the duplicate reads from AVPlayerLooper's queued copies.
        let player = AVPlayer(playerItem: item)
        self.player = player
        view.player = player
        observe(item, token: current)
        rateObserver = player.observe(\.timeControlStatus, options: .new) { player, _ in
            stream?.setPaused(player.timeControlStatus == .paused)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak player, weak self] _ in
            MainActor.assumeIsolated {
                guard self?.token == current, self?.player === player else { return }
                player?.seek(to: .zero)
                player?.play()
            }
        }
        player.play()
    }

    private func observe(_ item: AVPlayerItem?, token current: UUID) {
        statusObserver = item?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self, self.token == current else { return }
                if item.status == .readyToPlay { self.onReady?() }
                if item.status == .failed {
                    self.onError?(item.error?.localizedDescription ?? "The video could not be played.")
                }
            }
        }
    }

    func stop() {
        token = UUID()
        task?.cancel()
        task = nil
        statusObserver = nil
        itemObserver = nil
        rateObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player?.pause()
        looper?.disableLooping()
        if let queue = player as? AVQueuePlayer {
            queue.removeAllItems()
        } else {
            player?.replaceCurrentItem(with: nil)
        }
        view.player = nil
        looper = nil
        player = nil
        asset?.cancelLoading()
        asset = nil
        stream?.cancel()
        stream = nil
    }
}
