import SwiftUI
import os

/// A small per-renderer LRU. Pixel scale, zoom, viewport width and document identity
/// are part of invalidation; playhead movement and phone telemetry are not.
@MainActor final class ScoreTileCache {
  static let tileWidth = 512.0
  static let gutter = 64.0
  private struct Configuration: Equatable {
    let document: ObjectIdentifier
    let pointsPerQuarter: Double
    let height: Double
    let scale: Double
    let laneFraction: Double
  }
  private var configuration: Configuration?
  private var retainedGeometry: MusicalScoreGeometry?
  private var tiles: [Int: CGImage] = [:]
  private var recency: [Int] = []
  private(set) var rasterizations = 0
  private(set) var residentBytes = 0
  let byteLimit: Int
  private let signposter = OSSignposter(
    subsystem: "KEEx.AI.FlashlightsInTheDark", category: "ScoreRendering")
  init(byteLimit: Int = 64 * 1024 * 1024) { self.byteLimit = byteLimit }
  func image(
    index: Int, geometry: MusicalScoreGeometry, pointsPerQuarter: Double, height: Double,
    scale: Double, laneFraction: Double = 0.65
  ) -> CGImage? {
    let key = Configuration(
      document: ObjectIdentifier(geometry), pointsPerQuarter: pointsPerQuarter, height: height,
      scale: scale, laneFraction: laneFraction)
    if configuration != key {
      tiles.removeAll()
      recency.removeAll()
      residentBytes = 0
      configuration = key
      retainedGeometry = geometry
    }
    if let image = tiles[index] {
      recency.removeAll { $0 == index }
      recency.append(index)
      return image
    }
    let interval = signposter.beginInterval("Rasterize score tile")
    defer { signposter.endInterval("Rasterize score tile", interval) }
    let start = (Double(index) * Self.tileWidth - Self.gutter) / pointsPerQuarter
    let renderer = ImageRenderer(
      content: Canvas { context, size in
        ScoreTileDrawing.draw(
          context: &context, size: size, geometry: geometry, startQ: start,
          pointsPerQuarter: pointsPerQuarter, laneFraction: laneFraction)
      }.frame(width: Self.tileWidth + Self.gutter * 2, height: height).environment(
        \.colorScheme, .dark))
    renderer.scale = scale
    guard let image = renderer.cgImage else { return nil }
    rasterizations += 1
    let bytes = image.bytesPerRow * image.height
    while residentBytes + bytes > byteLimit, let oldest = recency.first {
      if let removed = tiles.removeValue(forKey: oldest) {
        residentBytes -= removed.bytesPerRow * removed.height
      }
      recency.removeFirst()
    }
    // Oversize images may be drawn once but never retained beyond the budget.
    if bytes <= byteLimit {
      tiles[index] = image
      recency.append(index)
      residentBytes += bytes
    }
    return image
  }
}

/// Shared by the raster tiles, fixed labels, and interactive divider.
struct ScoreVerticalLayout {
  let height: Double
  let fraction: Double
  var divider: Double { min(max(90, height * fraction), max(90, height - 112)) }
  var laneStep: Double { max(9, (divider - 31) / 6) }
  var staffScale: Double { max(0.8, (height - divider - 7) / 119) }
  var staffSpace: Double { 7 * staffScale }
  var clefGutter: Double { max(110, 3.2 * staffSpace + 16) }
  var trebleBottom: Double { divider + 7 + 46 * staffScale }
  var bassBottom: Double { divider + 7 + 102 * staffScale }
}

enum ScoreTileDrawing {
  static let colors = SmartphoneLanePalette.scorePartOrder.map { SmartphoneLanePalette.color(for: $0) }
  static func draw(
    context: inout GraphicsContext, size: CGSize, geometry: MusicalScoreGeometry, startQ: Double,
    pointsPerQuarter: Double, laneFraction: Double = 0.65
  ) {
    let vertical = ScoreVerticalLayout(height: size.height, fraction: laneFraction)
    let staffScale = vertical.staffScale
    let left = 0.0
    let endQ = startQ + size.width / pointsPerQuarter
    func x(_ quarter: Double) -> Double { (quarter - startQ) * pointsPerQuarter }
    func line(
      _ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ color: Color, _ width: Double = 1
    ) {
      var path = Path()
      path.move(to: CGPoint(x: x1, y: y1))
      path.addLine(to: CGPoint(x: x2, y: y2))
      context.stroke(path, with: .color(color), lineWidth: width)
    }
    for entry in geometry.beats.visible(from: startQ, through: endQ) {
      let beat = entry.value
      let px = x(entry.start)
      if px >= left && px <= size.width {
        line(px, 22, px, size.height, .white.opacity(beat.beat == 1 ? 0.3 : 0.08))
        if beat.beat == 1 || pointsPerQuarter >= 20 {
        context.draw(
          Text(beat.beat == 1 ? "M\(beat.measure)" : "\(beat.beat)").font(.system(size: 10))
            .foregroundColor(.white.opacity(0.8)), at: CGPoint(x: px + 3, y: 10),
          anchor: .topLeading)
        }
      }
    }
    for (i, lane) in geometry.lanes.enumerated() {
      let laneColor: Color = SpatialLightLane(rawValue: lane.key) == nil ? SmartphoneLanePalette.color(for: lane.key) : .white
      let laneStep = vertical.laneStep
      let y = 24.0 + Double(i) * laneStep

      for entry in lane.spans.visible(from: startQ, through: endQ) {
        let span = entry.value
        let a = max(left, x(entry.start))
        let b = min(size.width, x(entry.end))
        if b > a {
          context.fill(
            Path(CGRect(x: a, y: y, width: max(1, b - a), height: max(7, laneStep - 3))),
            with: .color(laneColor.opacity(0.15 + span.level * 0.85)))
        }
      }
      line(left, y + laneStep - 1, size.width, y + laneStep - 1, .white.opacity(0.12))
    }
    // Treble bottom E4 = diatonic 30; bass bottom G2 = 18.
    for (staff, bottom, base) in [("treble", vertical.trebleBottom, 30), ("bass", vertical.bassBottom, 18)] {
      for index in 0..<5 {
        line(
          left, bottom - Double(index) * 7 * staffScale, size.width, bottom - Double(index) * 7 * staffScale,
          .white.opacity(0.4))
      }

      for entry in (geometry.notes[staff]?.visible(from: startQ, through: endQ) ?? []) {
        let note = entry.value
        let start = x(entry.start)
        let end = x(entry.end)
        guard end >= left && start <= size.width else { continue }
        let y = bottom - Double(note.diatonic - base) * 3.5 * staffScale
        let color = colors[min(5, max(0, (Int(note.part.dropFirst()) ?? 1) - 1))]
        line(max(left, start), y, min(size.width, end), y, color.opacity(0.55), 3)
        if start >= left - 24 {
          if note.diatonic < base {
            for d in stride(from: base - 2, through: note.diatonic, by: -2) {
              let ly = bottom - Double(d - base) * 3.5 * staffScale
              line(start - 8, ly, start + 8, ly, .white.opacity(0.7))
            }
          } else if note.diatonic > base + 8 {
            for d in stride(from: base + 10, through: note.diatonic, by: 2) {
              let ly = bottom - Double(d - base) * 3.5 * staffScale
              line(start - 8, ly, start + 8, ly, .white.opacity(0.7))
            }
          }
          context.fill(
            Path(ellipseIn: CGRect(x: start - 4, y: y - 3, width: 8, height: 6)),
            with: .color(color))
          let accidental =
            note.accidental == 0
            ? "♮" : note.accidental == -1 ? "♭" : note.accidental == 1 ? "♯" : "\(note.accidental)"
          context.draw(
            Text(accidental).font(.system(size: 10)).foregroundColor(color),
            at: CGPoint(x: start - 10, y: y))
        }
      }
    }

  }
}

/// This subtree has no ConsoleState dependency. Only clock-anchor, document, zoom
/// or browsing changes cross its Equatable boundary; frame ticks stay local.
struct ScoreTimelineView: View, Equatable {
  let geometry: MusicalScoreGeometry
  let clock: PlaybackVisualClock
  let widthInQuarters: Double
  let viewportStartQuarter: Double?
  var laneFraction: Double = 0.65
  @Environment(\.displayScale) private var displayScale
  @State private var cache = ScoreTileCache()
  @State private var visible = true
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.geometry === rhs.geometry && lhs.clock == rhs.clock
      && lhs.widthInQuarters == rhs.widthInQuarters
      && lhs.viewportStartQuarter == rhs.viewportStartQuarter
      && lhs.laneFraction == rhs.laneFraction
  }
  var body: some View {
    GeometryReader { bounds in
      let vertical = ScoreVerticalLayout(height: bounds.size.height, fraction: laneFraction)
      let pointsPerQuarter = max(1, bounds.size.width - vertical.clefGutter) / widthInQuarters
      ZStack(alignment: .topLeading) {
        Color.black.opacity(0.3)
        if geometry.lanes.contains(where: { SpatialLightLane(rawValue: $0.key) != nil }) {
          Text("Spatial groups ↓ Stage R → L · audience L → R")
            .font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.consoleSilver)
            .lineLimit(1).minimumScaleFactor(0.7).padding(.leading, 5).padding(.top, 3)
            .help("Top to bottom: L6, L5, L4, L3, L2, L1. Ordered by named-group mean seat column; groups overlap. Performer perspective: stage right to left. Audience perspective: left to right. Display order only; routing is unchanged.")
        }
        // Fixed labels do not participate in playhead animation.
        Canvas { context, _ in
          for (i, lane) in geometry.lanes.enumerated() {
            context.draw(
              Text(lane.label).font(.system(size: bounds.size.height < 240 ? 9 : 12, weight: .semibold)).foregroundColor(
                SpatialLightLane(rawValue: lane.key) == nil ? SmartphoneLanePalette.textColor(for: lane.key) : .white),
              at: CGPoint(x: 5, y: 24 + vertical.laneStep * (Double(i) + 0.4)), anchor: .leading)
          }
          ScoreClefDrawing.draw(context: &context, vertical: vertical)
        }.frame(width: vertical.clefGutter)
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !clock.playing || !visible)) {
          _ in
          Canvas { context, size in
            let position = clock.position(at: ProcessInfo.processInfo.systemUptime)
            let quarter = geometry.document.quarter(at: position)
            let start = viewportStartQuarter ?? (quarter - widthInQuarters * 0.2)
            let pixelStart = start * pointsPerQuarter
            let first = Int(floor(pixelStart / ScoreTileCache.tileWidth))
            let last = Int(floor((pixelStart + size.width) / ScoreTileCache.tileWidth))
            for index in first...last {
              if let image = cache.image(
                index: index, geometry: geometry, pointsPerQuarter: pointsPerQuarter,
                height: size.height, scale: displayScale, laneFraction: laneFraction)
              {
                let x = Double(index) * ScoreTileCache.tileWidth - pixelStart
                var tileContext = context
                tileContext.clip(
                  to: Path(CGRect(x: x, y: 0, width: ScoreTileCache.tileWidth, height: size.height))
                )
                tileContext.draw(
                  Image(decorative: image, scale: displayScale),
                  in: CGRect(
                    x: x - ScoreTileCache.gutter, y: 0,
                    width: ScoreTileCache.tileWidth + ScoreTileCache.gutter * 2, height: size.height
                  ))
              }
            }
            let x = (quarter - start) * pointsPerQuarter
            if x >= 0 && x <= size.width {
              context.fill(
                Path(CGRect(x: x - 1, y: 0, width: 2, height: size.height)), with: .color(.white))
            }
          }
        }.frame(width: max(1, bounds.size.width - vertical.clefGutter)).clipped().offset(x: vertical.clefGutter)
      }
    }
    .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
  }
}
