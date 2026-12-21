import SwiftUI
import MediaPlayer

@available(iOS 15.0, *)
struct KaraokeLyricsView: View {
    var onDismiss: () -> Void
    @StateObject private var model: KaraokeLyricsViewModel
    private let options = UserDefaults.karaokeOptions

    init(trackId: String?, lyrics: KaraokeLyricsDto, onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        _model = StateObject(wrappedValue: KaraokeLyricsViewModel(trackId: trackId, lyrics: lyrics, onNoLyrics: onDismiss))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topTrailing) {
                if KaraokeGlass.isEnabled {
                    KaraokeGlassBackground().ignoresSafeArea()
                } else {
                    KaraokeBackgroundView()
                        .id(model.trackId)
                        .saturation(2.5)
                }

                Color.black
                    .opacity(0.35)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                if let lyrics = model.lyrics {
                    content(lyrics: lyrics, layouts: model.layouts, screenWidth: geo.size.width)
                        // A new song starts from its own scroll position and state.
                        .id(model.trackId)
                }
                closeButton
            }
        }
        .preferredColorScheme(.dark)
    }

    private func content(lyrics: KaraokeLyricsDto, layouts: [KaraokeLineLayout], screenWidth: CGFloat) -> some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30.0)) { _ in
            let currentMs = KaraokePlaybackTracker.shared.currentPositionMs()
            VStack(spacing: 0) {
                KaraokeScrollingLines(
                    lyrics: lyrics, layouts: layouts, options: options,
                    currentMs: currentMs,
                    activeLineIndex: activeLineIndex(in: lyrics, at: currentMs),
                    screenWidth: screenWidth
                )
                KaraokeTransportBar(currentMs: currentMs)
                    .environment(\.layoutDirection, .leftToRight)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
        }
    }

    private func activeLineIndex(in lyrics: KaraokeLyricsDto, at currentMs: Int) -> Int? {
        guard !lyrics.lines.isEmpty else { return nil }
        for (index, line) in lyrics.lines.enumerated().reversed() {
            if currentMs >= line.startMs {
                return index
            }
        }
        return nil
    }

    @ViewBuilder private var closeButtonBackground: some View {
        if KaraokeGlass.isEnabled {
            KaraokeGlassCapsule()
        } else {
            Circle().fill(Color.white.opacity(0.12))
        }
    }

    private var closeButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "chevron.down")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
                .padding(14)
                .background(closeButtonBackground)
        }
        .padding(.top, 50)
        .padding(.trailing, 20)
    }
}

// Karaoke UI upgrade v1
private enum KaraokeRowID: Hashable {
  case line(Int)
  case interlude(Int)
}

private struct KaraokeInterlude {
  let beforeLine: Int
  let startMs: Int
  let endMs: Int

  func contains(_ time: Int) -> Bool { time >= startMs && time < endMs }
  func progress(_ time: Int) -> Double {
    min(1, max(0, Double(time - startMs) / Double(max(1, endMs - startMs))))
  }
}

@available(iOS 15.0, *)
private struct KaraokeScrollingLines: View {
  let lyrics: KaraokeLyricsDto
  let layouts: [KaraokeLineLayout]
  let options: KaraokeOptions
  let currentMs: Int
  let activeLineIndex: Int?
  let screenWidth: CGFloat
  private let horizontalPadding: CGFloat = 24
  private let minimumGapMs = 4000

  private var synchronized: Bool {
    Set(lyrics.lines.map { $0.startMs }).count > 1
  }

  private var gaps: [Int: KaraokeInterlude] {
    guard synchronized else { return [:] }
    var result: [Int: KaraokeInterlude] = [:]
    var previousEnd = 0
    for (index, line) in lyrics.lines.enumerated() {
      guard index < layouts.count else { break }
      let start = line.startMs
      if start - previousEnd >= minimumGapMs {
        result[index] = KaraokeInterlude(
          beforeLine: index, startMs: previousEnd, endMs: start
        )
      }
      // Syllable timing describes the actual end of a phrase. If no
      // valid end exists, do not invent an instrumental gap.
      let end = layouts[index].words.joined().map { $0.endMs }.max() ?? start
      if end > start {
        previousEnd = max(previousEnd, end)
      } else {
        let next = index + 1
        previousEnd = max(previousEnd, next < lyrics.lines.count ? lyrics.lines[next].startMs : start)
      }
    }
    return result
  }

  var body: some View {
    let alignment = options.textAlignment.horizontalAlignment
    let flip: CGFloat = options.reversedDirection ? -1 : 1
    let interludes = gaps
    let interlude = interludes.values.first(where: { $0.contains(currentMs) })
    let focusedRow: KaraokeRowID? = interlude.map { .interlude($0.beforeLine) }
      ?? activeLineIndex.map { .line($0) }
    let canSeek = synchronized && KaraokePlayerCommands.shared.canSeek
    ScrollViewReader { proxy in
      ScrollView(showsIndicators: false) {
        VStack(alignment: alignment, spacing: 28) {
          Spacer().frame(height: 80)
          ForEach(Array(layouts.enumerated()), id: \.offset) { index, layout in
            if let gap = interludes[index] {
              KaraokeInterludeDots(
                progress: gap.progress(currentMs),
                active: gap.contains(currentMs),
                alignment: alignment
              )
              .id(KaraokeRowID.interlude(index))
              .padding(.horizontal, horizontalPadding)
              .scaleEffect(x: 1, y: flip)
            }
            if index < lyrics.lines.count {
              KaraokeLineView(
                layout: layout,
                currentMs: currentMs,
                isActiveLine: focusedRow == KaraokeRowID.line(index),
                availableWidth: max(0, screenWidth - horizontalPadding * 2),
                alignment: alignment
              )
              .padding(.horizontal, horizontalPadding)
              .contentShape(Rectangle())
              .onTapGesture {
                guard canSeek else { return }
                _ = KaraokePlayerCommands.shared.seek(toMs: lyrics.lines[index].startMs)
              }
              .accessibilityHint(canSeek ? Text("Seek to this line") : Text(""))
              .id(KaraokeRowID.line(index))
              .scaleEffect(x: 1, y: flip)
            }
          }
          KaraokeCreditsFooterView(lyrics: lyrics).scaleEffect(x: 1, y: flip)
          Spacer().frame(height: 200)
        }
        .frame(maxWidth: .infinity)
      }
      .onAppear {
        if let row = focusedRow { proxy.scrollTo(row, anchor: .center) }
      }
      .onChange(of: focusedRow) { row in
        guard let row = row else { return }
        withAnimation(.timingCurve(0.3, 1.1, 0.7, 1, duration: 0.65)) {
          proxy.scrollTo(row, anchor: .center)
        }
      }
      .scaleEffect(x: 1, y: flip)
    }
    .environment(\.layoutDirection, lyrics.isRTL ? .rightToLeft : .leftToRight)
  }
}

@available(iOS 15.0, *)
private struct KaraokeInterludeDots: View {
  let progress: Double
  let active: Bool
  let alignment: HorizontalAlignment
  private var horizontal: Alignment {
    if alignment == .center { return .center }
    if alignment == .trailing { return .trailing }
    return .leading
  }
  var body: some View {
    HStack(spacing: 10) {
      ForEach(0..<3, id: \.self) { index in
        let fill = min(1, max(0, progress * 3 - Double(index)))
        ZStack(alignment: .leading) {
          Circle().fill(Color.white.opacity(active ? 0.25 : 0.14))
          Circle()
            .fill(Color.white.opacity(active ? 0.95 : 0.26))
            .mask(alignment: .leading) {
              Rectangle().frame(width: 12 * CGFloat(fill))
            }
            .shadow(color: .white.opacity(active ? fill * 0.55 : 0), radius: 6)
        }
        .frame(width: 12, height: 12)
      }
    }
    .environment(\.layoutDirection, .leftToRight)
    .frame(maxWidth: .infinity, alignment: horizontal)
    .frame(height: 24)
    .accessibilityLabel(Text("Instrumental interlude"))
  }
}

@available(iOS 15.0, *)
private struct KaraokeTransportBar: View {
  let currentMs: Int
  @State private var scrubSeconds: Double?

  private var duration: Double {
    let value = KaraokePlaybackTracker.shared.durationSeconds()
    if value > 0 { return value }
    let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
    return (info?[MPMediaItemPropertyPlaybackDuration] as? NSNumber)?.doubleValue ?? 0
  }

  private func format(_ seconds: Double) -> String {
    let whole = Int(max(0, seconds.isFinite ? seconds : 0))
    return String(format: "%d:%02d", whole / 60, whole % 60)
  }

  var body: some View {
    let player = KaraokePlayerCommands.shared
    let playing = KaraokePlaybackTracker.shared.isPlaying()
    let elapsed = Double(currentMs) / 1000
    let length = duration
    let seekable = player.canSeek && length.isFinite && length > 0
    let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
    let title = info?[MPMediaItemPropertyTitle] as? String
    let artist = info?[MPMediaItemPropertyArtist] as? String
    VStack(spacing: 5) {
      if let title = title, !title.isEmpty {
        Text(title)
          .font(.system(size: 14, weight: .semibold))
          .lineLimit(1)
        if let artist = artist, !artist.isEmpty {
          Text(artist)
            .font(.system(size: 11))
            .foregroundColor(.white.opacity(0.7))
            .lineLimit(1)
        }
      }
      if length.isFinite && length > 0 {
        HStack(spacing: 10) {
          Text(format(scrubSeconds ?? elapsed))
          Slider(
            value: Binding(
              get: { min(length, max(0, scrubSeconds ?? elapsed)) },
              set: { scrubSeconds = $0 }
            ),
            in: 0...length,
            onEditingChanged: { editing in
              if editing {
                scrubSeconds = min(length, max(0, elapsed))
              } else if let value = scrubSeconds {
                _ = player.seek(toMs: Int(value * 1000))
                scrubSeconds = nil
              }
            }
          )
          .tint(.white)
          .disabled(!seekable)
          .accessibilityLabel(Text("Playback position"))
          Text(format(length))
        }
        .font(.system(size: 11, weight: .medium).monospacedDigit())
        .foregroundColor(.white.opacity(0.8))
      }
      HStack(spacing: 30) {
        control("backward.end.fill", "Previous track", enabled: player.canPrevious, action: player.previous)
        control(playing ? "pause.fill" : "play.fill", playing ? "Pause" : "Play",
                enabled: player.canToggle(isPlaying: playing), size: 25) {
          player.toggle(isPlaying: playing)
        }
        control("forward.end.fill", "Next track", enabled: player.canNext, action: player.next)
      }
    }
    .foregroundColor(.white)
    .padding(.horizontal, 18)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity)
    .background(
      RoundedRectangle(cornerRadius: 20)
        .fill(Color.black.opacity(0.48))
    )
  }

  private func control(_ icon: String, _ label: String, enabled: Bool,
                       size: CGFloat = 20, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: icon)
        .font(.system(size: size, weight: .semibold))
        .frame(width: 44, height: 44)
        .foregroundColor(.white.opacity(enabled ? 1 : 0.28))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!enabled)
    .accessibilityLabel(Text(label))
  }
}
