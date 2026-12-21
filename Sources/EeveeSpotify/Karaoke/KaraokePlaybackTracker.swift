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
        let isPlaying: Bool = (safeValue("isPlaying") as? Bool) ?? lastIsPlaying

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

// Karaoke UI upgrade v1
// Commands are sent only to a live Spotify object and only when the
// Objective-C method signature matches the call we intend to make.
final class KaraokePlayerCommands {
  static let shared = KaraokePlayerCommands()
  private weak var observable: NSObject?
  private weak var service: NSObject?
  private weak var stateful: NSObject?
  private weak var callbackPlayer: NSObject?
  private init() {}

  func capture(observable object: AnyObject, service owner: AnyObject) {
    DispatchQueue.main.async {
      self.observable = object as? NSObject
      let newService = owner as? NSObject
      if self.service !== newService || self.stateful == nil {
        self.service = newService
        self.stateful = self.resolveStateful()
      }
    }
  }

  func captureCallbackPlayer(_ object: AnyObject) {
    DispatchQueue.main.async {
      self.callbackPlayer = object as? NSObject
    }
  }

  private let playNames = ["resume", "play", "resumePlayback", "playPlayback"]
  private let pauseNames = ["pause", "pausePlayback"]
  private let toggleNames = ["togglePlayPause", "togglePlayback", "playPause"]
  private let nextNames = ["skipToNextTrack", "skipToNext", "nextTrack"]
  private let previousNames = ["skipToPreviousTrack", "skipToPrevious", "previousTrack"]
  private let seekNames = ["seekTo:", "seekToPosition:", "seekToMs:", "seekToPositionInMs:"]

  // Called on the UI thread. Some Spotify versions expose commands on
  // provideStatefulPlayer rather than the observer-facing object.
  private func resolveStateful() -> NSObject? {
    if let service = service {
      let selector = NSSelectorFromString("provideStatefulPlayer")
      if let method = class_getInstanceMethod(object_getClass(service), selector),
         method_getNumberOfArguments(method) == 2,
         returnType(method).hasPrefix("@"),
         let object = service.perform(selector)?.takeUnretainedValue() as? NSObject {
        return object
      }
    }
    return nil
  }

  private func targets() -> [NSObject] {
    var result: [NSObject] = []
    for candidate in [stateful, callbackPlayer, observable, service] {
      if let candidate = candidate, !result.contains(where: { $0 === candidate }) {
        result.append(candidate)
      }
    }
    return result
  }

  private func returnType(_ method: Method) -> String {
    guard let raw = method_copyReturnType(method) else { return "" }
    defer { free(raw) }
    return String(cString: raw)
  }

  private func argumentType(_ method: Method) -> String {
    guard let raw = method_copyArgumentType(method, 2) else { return "" }
    defer { free(raw) }
    return String(cString: raw)
  }

  private func find(_ names: [String], scalar: Bool = false)
    -> (NSObject, Selector, Method)? {
    for object in targets() {
      for name in names {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector),
              let method = class_getInstanceMethod(object_getClass(object), selector),
              returnType(method) == "v",
              method_getNumberOfArguments(method) == (scalar ? 3 : 2)
        else { continue }
        if scalar && !["d", "f", "q", "Q", "i", "I"].contains(argumentType(method)) {
          continue
        }
        return (object, selector, method)
      }
    }
    return nil
  }

  func canToggle(isPlaying: Bool) -> Bool {
    find(isPlaying ? pauseNames : playNames) != nil || find(toggleNames) != nil
  }
  var canNext: Bool { find(nextNames) != nil }
  var canPrevious: Bool { find(previousNames) != nil }
  var canSeek: Bool { find(seekNames, scalar: true) != nil }

  private func send(_ names: [String]) -> Bool {
    guard let (object, selector, method) = find(names) else { return false }
    typealias Function = @convention(c) (AnyObject, Selector) -> Void
    let function = unsafeBitCast(method_getImplementation(method), to: Function.self)
    function(object, selector)
    return true
  }

  func toggle(isPlaying: Bool) {
    if !send(isPlaying ? pauseNames : playNames) {
      _ = send(toggleNames)
    }
  }
  func next() { _ = send(nextNames) }
  func previous() { _ = send(previousNames) }

  @discardableResult
  func seek(toMs milliseconds: Int) -> Bool {
    guard milliseconds >= 0,
          let (object, selector, method) = find(seekNames, scalar: true)
    else { return false }
    let type = argumentType(method)
    let impl = method_getImplementation(method)
    let explicitlyMs = NSStringFromSelector(selector).lowercased().contains("ms")
    // Follow the existing SponsorBlock convention: a Double seek is
    // in seconds unless the selector explicitly mentions ms.
    // Other supported numeric encodings use milliseconds.
    let ms = Double(milliseconds)
    let floating = type == "d" && !explicitlyMs ? ms / 1000 : ms
    switch type {
    case "d":
      typealias F = @convention(c) (AnyObject, Selector, Double) -> Void
      unsafeBitCast(impl, to: F.self)(object, selector, floating)
    case "f":
      typealias F = @convention(c) (AnyObject, Selector, Float) -> Void
      unsafeBitCast(impl, to: F.self)(object, selector, Float(floating))
    case "q":
      typealias F = @convention(c) (AnyObject, Selector, Int64) -> Void
      unsafeBitCast(impl, to: F.self)(object, selector, Int64(milliseconds))
    case "Q":
      typealias F = @convention(c) (AnyObject, Selector, UInt64) -> Void
      unsafeBitCast(impl, to: F.self)(object, selector, UInt64(milliseconds))
    case "i":
      typealias F = @convention(c) (AnyObject, Selector, Int32) -> Void
      unsafeBitCast(impl, to: F.self)(object, selector, Int32(clamping: milliseconds))
    case "I":
      typealias F = @convention(c) (AnyObject, Selector, UInt32) -> Void
      unsafeBitCast(impl, to: F.self)(object, selector, UInt32(clamping: milliseconds))
    default:
      return false
    }
    writeDebugLog("[Karaoke] seek \(milliseconds)ms via \(NSStringFromSelector(selector)) type=\(type)")
    return true
  }
}
