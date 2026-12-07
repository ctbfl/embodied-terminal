import AVKit

/// Native looping playback shared by the compact and expanded preview.
@MainActor
final class RemotePreviewVideoPlayback {
    let view = AVPlayerView()
    var onError: ((String) -> Void)?

    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var asset: AVURLAsset?
    private var task: Task<Void, Never>?
    private var itemObserver: NSKeyValueObservation?
    private var statusObserver: NSKeyValueObservation?
    private var token = UUID()

    init() {
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = true
        view.allowsPictureInPicturePlayback = false
    }

    func play(file: URL) {
        stop()
        let asset = AVURLAsset(url: file)
        self.asset = asset
        let current = token
        task = Task { @MainActor [weak self] in
            do {
                _ = try await asset.load(.duration)
                guard let self, self.token == current, !Task.isCancelled else { return }

                let player = AVQueuePlayer()
                self.player = player
                self.view.player = player
                self.itemObserver = player.observe(\.currentItem, options: [.initial, .new]) { [weak self] player, _ in
                    DispatchQueue.main.async {
                        guard let self, self.token == current else { return }
                        self.observe(player.currentItem, token: current)
                    }
                }
                self.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset))
                player.play()
            } catch {
                guard let self, self.token == current, !Task.isCancelled else { return }
                self.onError?(error.localizedDescription)
            }
        }
    }

    private func observe(_ item: AVPlayerItem?, token current: UUID) {
        statusObserver = item?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self, self.token == current, item.status == .failed else { return }
                self.onError?(item.error?.localizedDescription ?? "The video could not be played.")
            }
        }
    }

    func stop() {
        token = UUID()
        task?.cancel()
        task = nil
        statusObserver = nil
        itemObserver = nil
        player?.pause()
        looper?.disableLooping()
        player?.removeAllItems()
        view.player = nil
        looper = nil
        player = nil
        asset?.cancelLoading()
        asset = nil
    }
}
