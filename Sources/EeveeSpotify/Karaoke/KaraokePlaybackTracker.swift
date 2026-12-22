import Foundation
import ObjectiveC.runtime

/// Tracks live playback position and the current track's Spotify ID, for the
/// karaoke overlay's animation loop.
///
/// Kept as its own observer/store (registered separately, see
/// KaraokeHooks.x.swift) rather than reading through SponsorBlockSkipper
/// directly, so the karaoke feature has no dependency on SponsorBlock being
/// enabled or its internal state machine.
final class KaraokePlaybackTracker {
    static let shared = KaraokePlaybackTracker()

    private let queue = DispatchQueue(label: "com.eevee.karaoke.playback")

    private var lastPosition: Double = 0
    private var lastDuration: Double = 0
    private var lastPositionStamp: TimeInterval = 0
    private var lastPlaybackSpeed: Double = 1.0
    private var lastIsPlaying: Bool = false
    private var lastTrackId: String?
    // Only ever set from the player observer, unlike lastTrackId (which a lyrics fetch also sets).
    private var observedTrackId: String?

    private var didDumpStateShape = false

    private init() {}

    /// Call from the player-state-change observer with the raw state object.
    ///
    /// The key names below ("track"/"URI"/"position"/"playbackSpeed"/
    /// "isPlaying") were the assumed shape of the OLD SPTPlayerServiceImplementation
    /// -addPlayerObserver: callback's state object. As of the 9.1.78 IPA I
    /// inspected, that whole registration path doesn't exist anymore — the
    /// real one is SPTEsperantoPlayer (obtained via provideStateObservable(),
    /// see KaraokeHooks.x.swift) calling didChangeState: with an SPTPlayerState
    /// object, which is a DIFFERENT class than whatever the old assumed shape
    /// was modeled on, and its actual property names haven't been confirmed
    /// yet.
    ///
    /// Every value(forKey:) below is now guarded with responds(to:) first —
    /// calling value(forKey:) with a key the object doesn't actually have
    /// raises an uncatchable NSException (an actual crash, not a Swift nil),
    /// so guessing these key names unguarded against a still-unconfirmed
    /// class would be a real regression risk now that this is actually being
    /// called (previously safe purely because the broken hook meant this
    /// function was never invoked in practice). If any of these keys turn
    /// out wrong, this just silently keeps the previous/default value for
    /// that field rather than crashing — see the one-time dump below for
    /// getting the REAL key names for a proper follow-up fix.
    func processStateChange(state: AnyObject) {
        if !didDumpStateShape {
            didDumpStateShape = true
            karaokeDumpClassMethods("playerState", of: state)
        }

        func safeValue(_ key: String) -> Any? {
            guard state.responds(to: Selector(key)) else { return nil }
            return state.value(forKey: key)
        }

        let trackObj = safeValue("track") as AnyObject?
        let uriObj: Any? = trackObj.flatMap { obj -> Any? in
            guard obj.responds(to: Selector("URI")) else { return nil }
            return obj.value(forKey: "URI")
        }
        let uriString: String = {
            if let s = uriObj as? String { return s }
            if let u = uriObj as? URL { return u.absoluteString }
            return ""
        }()

        let isAdFlag = ( trackObj?.responds(to: Selector(("isAd"))) == true )
            ? (trackObj?.value(forKey: "isAd") as? Bool ?? false)
            : false
        if isAdFlag || uriString.hasPrefix("spotify:ad:") {
            writeDebugLog("[ORACLE][AD_LEAK] Player entered ad track! uri=\(uriString) isAd=\(isAdFlag)")
        }

        // spotify:track:<id> — same extraction style used elsewhere in the
        // codebase for episode URIs (extractEpisodeID in SponsorBlockSkipper).
        let trackId: String? = uriString.hasPrefix("spotify:track:")
            ? String(uriString.dropFirst("spotify:track:".count))
            : nil

        let durationRaw = (safeValue("duration") as? NSNumber)?.doubleValue ?? 0
        let positionRaw: Double = (safeValue("position") as? NSNumber)?.doubleValue ?? lastPosition
        let playbackSpeed: Double = (safeValue("playbackSpeed") as? NSNumber)?.doubleValue ?? lastPlaybackSpeed
        let isPaused = (safeValue("isPaused") as? Bool) ?? false
        let isPlaying: Bool = ((safeValue("isPlaying") as? Bool) ?? lastIsPlaying) && !isPaused

        // A state whose item is not a music track (podcast episode, ad, local file)
        // means the previous track's lyrics no longer apply.
        let isNonTrackItem = trackId == nil && !uriString.isEmpty

        queue.async {
            self.lastPosition = positionRaw
            if durationRaw.isFinite && durationRaw > 0 {
                self.lastDuration = durationRaw > 10000 ? durationRaw / 1000 : durationRaw
            } else if trackId != self.observedTrackId {
                self.lastDuration = 0
            }
            self.lastPositionStamp = self.uptimeSec()
            self.lastPlaybackSpeed = playbackSpeed
            self.lastIsPlaying = isPlaying

            let previousTrackId = self.lastTrackId
            let previousObservedTrackId = self.observedTrackId
            if let trackId = trackId, !trackId.isEmpty {
                self.lastTrackId = trackId
                self.observedTrackId = trackId
            } else if isNonTrackItem {
                self.lastTrackId = nil
                self.observedTrackId = nil
            }
            // Button visibility follows the track, so tell it when the track changes.
            if self.lastTrackId != previousTrackId || self.observedTrackId != previousObservedTrackId {
                KaraokeLyricsStore.shared.notify()
            }
            // Offline, the new song's saved lyrics fill the custom lyrics button and the
            // lyrics header (no-op online).
            if let trackId = self.observedTrackId, trackId != previousObservedTrackId {
                publishSavedLyrics(trackId: trackId)
            }
        }
    }

    /// A lyrics request names the playing track only while the player observer has reported
    /// none: Spotify also asks lyrics for the songs around the playing one.
    func updateTrackIdFromLyricsFetch(_ trackId: String) {
        guard !trackId.isEmpty else { return }
        queue.async {
            guard self.lastTrackId != trackId else { return }
            self.lastTrackId = trackId
            if self.observedTrackId == nil { KaraokeLyricsStore.shared.notify() }
        }
    }

    /// Estimated current playback position in milliseconds, interpolated
    /// between actual state-change callbacks the same way SponsorBlockSkipper
    /// does — needed because callbacks don't fire every frame, but the
    /// karaoke animation needs a smooth value every frame.
    func currentPositionMs() -> Int {
        queue.sync {
            let elapsed = (lastPositionStamp == 0) ? 0 : (uptimeSec() - lastPositionStamp)
            let estSeconds = lastIsPlaying
                ? lastPosition + elapsed * lastPlaybackSpeed
                : lastPosition
            return Int(max(0, estSeconds) * 1000)
        }
    }

    /// The track the player itself reports as playing, or nil when the observer hasn't reported one.
    func playerReportedTrackId() -> String? {
        queue.sync { observedTrackId }
    }

    /// The player's own track, or the one a lyrics request last named when the player reports none.
    func currentTrackId() -> String? {
        queue.sync { observedTrackId ?? lastTrackId }
    }

    func durationSeconds() -> Double { queue.sync { lastDuration } }

    func isPlaying() -> Bool {
        queue.sync { lastIsPlaying }
    }

    private func uptimeSec() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
    }
}

// Karaoke native playback bridge v2
// Reuse the same playback controller as PlayerGestures. Do not send
// guessed commands or construct private command-options objects.
final class KaraokePlayerCommands {
  static let shared = KaraokePlayerCommands()
  private var inspectedClasses = Set<String>()
  private init() {}

  // The protocol is the existing one used by PlayerGestures.
  // Check that the retained-by-Spotify controller exposes the selectors
  // before making the protocol cast, exactly as with the gesture bridge.
  private func native(_ required: [String]) -> NowPlayingPlayback? {
    guard let controller = PlayerGestures.playback,
          required.allSatisfy({ controller.responds(to: NSSelectorFromString($0)) })
    else { return nil }
    return unsafeBitCast(controller, to: NowPlayingPlayback.self)
  }

  var isPlaying: Bool {
    if let player = native(["isPaused"]) {
      return !player.isPaused
    }
    return KaraokePlaybackTracker.shared.isPlaying()
  }

  func canToggle(isPlaying: Bool) -> Bool {
    native(["setPaused:", "isPaused"]) != nil
  }

  var canNext: Bool {
    native(["skipToNextWhileDragging:"]) != nil
  }

  var canPrevious: Bool {
    native(["skipToPreviousWhileDragging:"]) != nil
  }

  var canSeek: Bool {
    guard let player = native(["seekingAllowed", "seekForwardBySeconds:", "seekBackwardBySeconds:"]) else {
      return false
    }
    return player.seekingAllowed
  }

  func toggle(isPlaying: Bool) {
    guard let player = native(["setPaused:", "isPaused"]) else { return }
    // Read the current native state at tap time, not the last rendered value.
    let paused = !player.isPaused
    player.setPaused(paused)
    writeDebugLog("[KaraokeTransport] setPaused=\(paused)")
  }

  func next() {
    guard let player = native(["skipToNextWhileDragging:"]) else { return }
    player.skipToNextWhileDragging(false)
    writeDebugLog("[KaraokeTransport] next")
  }

  func previous() {
    guard let player = native(["skipToPreviousWhileDragging:"]) else { return }
    player.skipToPreviousWhileDragging(false)
    writeDebugLog("[KaraokeTransport] previous")
  }

  @discardableResult
  func seek(toMs milliseconds: Int) -> Bool {
    guard milliseconds >= 0,
          let player = native(["seekingAllowed", "seekForwardBySeconds:", "seekBackwardBySeconds:"]),
          player.seekingAllowed
    else { return false }

    let currentMs = KaraokePlaybackTracker.shared.currentPositionMs()
    let delta = (Double(milliseconds) - Double(currentMs)) / 1000.0
    guard delta.isFinite else { return false }
    if delta > 0 {
      player.seekForwardBySeconds(delta)
    } else if delta < 0 {
      player.seekBackwardBySeconds(-delta)
    }
    writeDebugLog("[KaraokeTransport] seek target=\(milliseconds)ms delta=\(delta)s")
    return true
  }

  // Read-only diagnostic: if a future version removes the native
  // controller, retain actual backend signatures in the debug log.
  func inspect(_ object: AnyObject) {
    guard let object = object as? NSObject else { return }
    DispatchQueue.main.async {
      let name = NSStringFromClass(type(of: object))
      guard self.inspectedClasses.insert(name).inserted else { return }
      let names = ["pause:", "resume:", "seekTo:",
                   "skipToNextTrackWithOptions:", "skipToPreviousTrackWithOptions:"]
      for name in names {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(object_getClass(object), sel)
        else { continue }
        let raw: UnsafePointer<CChar>? = method_getTypeEncoding(method)
        let encoding = raw.map { String(cString: $0) } ?? "?"
        writeDebugLog("[KaraokeTransport] backend \(name) encoding=\(encoding)")
      }
    }
  }
}
