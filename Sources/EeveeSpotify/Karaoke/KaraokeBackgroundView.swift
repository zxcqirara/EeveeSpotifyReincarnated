import SwiftUI
import UIKit

// Karaoke UI upgrade v1
// A low-frequency, artwork-derived animated gradient. It deliberately does
// not depend on a separate .metallib being present in a sideloaded IPA.
@available(iOS 15.0, *)
struct KaraokeBackgroundView: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var colors: [Color] = [
    Color(red: 0.07, green: 0.35, blue: 0.45),
    Color(red: 0.10, green: 0.32, blue: 0.53),
    Color(red: 0.12, green: 0.18, blue: 0.34)
  ]
  @State private var generation = UUID()

  var body: some View {
    GeometryReader { geo in
      TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: reduceMotion)) { timeline in
        let t = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
        let radius = max(geo.size.width, geo.size.height)
        ZStack {
          Color.black
          colors[0].opacity(0.36)
          blob(colors[0], x: 0.17 + 0.20 * sin(t * 0.13),
               y: 0.23 + 0.16 * cos(t * 0.11), radius: radius * 0.70)
          blob(colors[1], x: 0.76 + 0.16 * cos(t * 0.09),
               y: 0.38 + 0.20 * sin(t * 0.15), radius: radius * 0.65)
          blob(colors[2], x: 0.45 + 0.26 * sin(t * 0.08 + 2),
               y: 0.84 + 0.12 * cos(t * 0.12), radius: radius * 0.60)
          blob(colors[1].opacity(0.70), x: 0.07 + 0.18 * cos(t * 0.10 + 1),
               y: 0.77 + 0.12 * sin(t * 0.14), radius: radius * 0.48)
        }
      }
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
    .onAppear {
      loadArtwork()
      // Now-playing metadata can arrive just after a track transition.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { loadArtwork() }
    }
  }

  private func blob(_ color: Color, x: Double, y: Double, radius: CGFloat) -> some View {
    RadialGradient(
      colors: [color, color.opacity(0)],
      center: UnitPoint(x: CGFloat(x), y: CGFloat(y)),
      startRadius: 0,
      endRadius: max(1, radius)
    )
  }

  private func loadArtwork() {
    guard let image = AlbumArtLocator.currentAlbumArt() else { return }
    let token = UUID()
    generation = token
    DispatchQueue.global(qos: .userInitiated).async {
      let palette = AlbumArtColorExtractor.dominantColors(from: image, count: 3)
      guard !palette.isEmpty else { return }
      let next = (0..<3).map { Color(palette[$0 % palette.count]) }
      DispatchQueue.main.async {
        guard generation == token else { return }
        withAnimation(.easeInOut(duration: 0.9)) { colors = next }
      }
    }
  }
}
