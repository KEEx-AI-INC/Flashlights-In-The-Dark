import SwiftUI
import AppKit

extension Color {
    /// Near-black forest charcoal: a restrained green bias without saturated surfaces.
    static let forestCanvas = Color(red: 2/255, green: 4/255, blue: 3/255)
    static let forestPanel = Color(red: 1/255, green: 2/255, blue: 2/255)
    static let forestRaised = Color(red: 4/255, green: 6/255, blue: 5/255)
    static let forestInset = Color(red: 0/255, green: 1/255, blue: 1/255)
    static let deepPurple = forestCanvas

    /// Minty glow for active torches  ≈ #80FFCC
    static let mintGlow   = Color(red: 0.50, green: 1.00, blue: 0.80)

    /// Slot outline colors
    static let royalBlue  = Color(red: 8/255,  green: 0/255,  blue: 240/255)
    static let brightRed  = Color(red: 240/255, green: 8/255,  blue: 0/255)
    static let slotGreen  = Color(red: 41/255, green: 240/255, blue: 0/255)
    static let slotPurple = Color(red: 110/255, green: 0/255, blue: 240/255)
    static let slotYellow = Color(red: 240/255, green: 173/255, blue: 0/255)
    static let lightRose  = Color(red: 255/255, green: 184/255, blue: 217/255)
    static let slotOrange = Color(red: 240/255, green: 81/255, blue: 0/255)
    static let hotMagenta = Color(red: 1.0, green: 0.0, blue: 215/255)
    static let skyBlue    = Color(red: 158/255, green: 228/255, blue: 1.0)

    /// Always-on overlay color – dark forest tint
    static let purpleNavy = forestPanel
}

/// One role palette shared by the score's lanes and seating-card role/name text.
/// Shadow, reserve and unreviewed roles have no implied six-lane assignment.
enum SmartphoneLanePalette {
    static let scorePartOrder = ["soprano_l1", "soprano_l2", "alto_l1", "alto_l2", "tenor_l", "bass_l"]
    /// Seating-only family colors do not assign shadow singers to a light lane.
    static func seatingColorRole(for role: String) -> String? {
        if scorePartOrder.contains(role) { return role }
        switch role {
        case "soprano_shadow": return "soprano_l1"
        case "alto_shadow": return "alto_l1"
        case "baritone_shadow": return "bass_l"
        default: return nil
        }
    }

    struct SeatingTones {
        let bright: Color
        let dim: Color
    }

    static func seatingTones(for role: String) -> SeatingTones {
        let base = seatingColorRole(for: role).map { color(for: $0) } ?? .gray
        let native = NSColor(base).usingColorSpace(.sRGB) ?? .gray
        return SeatingTones(
            bright: Color(nsColor: native.blended(withFraction: 0.16, of: .white) ?? native),
            dim: Color(nsColor: native.blended(withFraction: 0.58, of: .black) ?? native))
    }

    /// Lighten only small text; swatches and musical spans retain canonical RGB.
    static func textColor(for role: String) -> Color {
        role == "alto_l2" ? seatingTones(for: role).bright : color(for: role)
    }

    static func color(for role: String) -> Color {
        switch role {
        // Functional performer mapping: Sopranos pink/magenta, Altos purple, Tenor/Bass mint/aqua.
        // Independent of the canonical brand palette and spatial white light lanes.
        case "soprano_l1": return Color(.sRGB, red: 255/255, green: 0/255, blue: 119/255, opacity: 1)
        case "soprano_l2": return Color(.sRGB, red: 255/255, green: 176/255, blue: 202/255, opacity: 1)
        case "alto_l1": return Color(.sRGB, red: 172/255, green: 107/255, blue: 241/255, opacity: 1)
        case "alto_l2": return Color(.sRGB, red: 83/255, green: 0/255, blue: 241/255, opacity: 1)
        case "tenor_l": return Color(.sRGB, red: 168/255, green: 241/255, blue: 241/255, opacity: 1)
        case "bass_l": return Color(.sRGB, red: 0/255, green: 255/255, blue: 204/255, opacity: 1)
        default: return .white
        }
    }
}

/// Window-driven density keeps the performance overview readable without scaling text.
struct ConsoleLayout {
    var size = CGSize(width: 1600, height: 1000)
    var verticalExpansion: CGFloat = 0
    var seatExpansionOverride: CGFloat?
    var timelineHeightOverride: CGFloat?
    var faderExpansionOverride: CGFloat?
    var compactMixerStrips = false
    var seatExpansion: CGFloat { seatExpansionOverride ?? (verticalExpansion * 0.25 / 5) }
    var scoreExpansion: CGFloat { verticalExpansion * 0.75 }
    var faderExpansion: CGFloat { faderExpansionOverride ?? (size.width >= 1800 ? scoreExpansion * 0.5 : 0) }
    var small: Bool { size.height < 1000 || size.width < 1200 }
    var seatHeight: CGFloat { (small ? 32 : 54) + seatExpansion }
    var reserveHeight: CGFloat { (small ? 26 : 38) + seatExpansion }
    var timelineHeight: CGFloat { timelineHeightOverride ?? ((size.width >= 1800 ? 350 : small ? 210 : 260) + scoreExpansion) }
}
private struct ConsoleLayoutKey: EnvironmentKey {
    static let defaultValue = ConsoleLayout()
}
extension EnvironmentValues {
    var consoleLayout: ConsoleLayout {
        get { self[ConsoleLayoutKey.self] }
        set { self[ConsoleLayoutKey.self] = newValue }
    }
}

/// Shared split geometry keeps saved proportions usable after window/display changes.
enum ConsoleSplitGeometry {
    static let handleThickness: CGFloat = 56
    static func firstLength(total: CGFloat, fraction: Double, firstMinimum: CGFloat, secondMinimum: CGFloat) -> CGFloat {
        let available = max(0, total - ConsoleSplitGeometry.handleThickness)
        let minimumSum = firstMinimum + secondMinimum
        if available < minimumSum { return available * firstMinimum / max(1, minimumSum) }
        let normalized = fraction.isFinite ? min(1, max(0, fraction)) : 0.5
        return min(available - secondMinimum, max(firstMinimum, available * normalized))
    }
}

enum ConsoleLayoutPreferences {
    // Score-first performance layout with paired mixer banks and compact light lanes.
    // Divider edits belong to the current window session; saved user preferences are untouched.
    static let seatingFraction = 0.22
    static let mixerFraction = 0.27
    static let laneFraction = 0.13
    static let banksFraction = 0.60
    static let resetNotification = Notification.Name("ConsoleLayoutReset")
    static func reset() {
        NotificationCenter.default.post(name: resetNotification, object: nil)
    }
}

/// The handle owns its gestures; neither pane receives drag or double-click events.
struct ConsoleSplitPane<First: View, Second: View>: View {
    let axis: Axis
    let label: String
    let defaultFraction: Double
    let firstMinimum: CGFloat
    let secondMinimum: CGFloat
    let first: (CGFloat) -> First
    let second: (CGFloat) -> Second
    let isFirstCollapsed: Bool
    @State private var fraction: Double
    @State private var dragStart: CGFloat?
    @State private var liveFraction: Double?
    @State private var coordinateID = UUID()

    init(axis: Axis, key: String, label: String, defaultFraction: Double = 0.5,
         firstMinimum: CGFloat, secondMinimum: CGFloat, isFirstCollapsed: Bool = false,
         @ViewBuilder first: @escaping (CGFloat) -> First,
         @ViewBuilder second: @escaping (CGFloat) -> Second) {
        self.axis = axis; self.label = label; self.defaultFraction = defaultFraction
        self.firstMinimum = firstMinimum; self.secondMinimum = secondMinimum
        self.first = first; self.second = second
        self.isFirstCollapsed = isFirstCollapsed
        _fraction = State(initialValue: defaultFraction)
    }

    var body: some View {
        GeometryReader { geometry in
            let horizontal = axis == .horizontal
            let total = horizontal ? geometry.size.width : geometry.size.height
            let handleThickness = isFirstCollapsed ? 0 : ConsoleSplitGeometry.handleThickness
            let available = max(1, total - handleThickness)
            let length = isFirstCollapsed ? 0 : ConsoleSplitGeometry.firstLength(total: total, fraction: liveFraction ?? fraction,
                                                          firstMinimum: firstMinimum, secondMinimum: secondMinimum)
            let stack = horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            stack {
                first(length)
                    .accessibilityHidden(isFirstCollapsed)
                    .allowsHitTesting(!isFirstCollapsed)
                    .frame(width: horizontal ? length : nil, height: horizontal ? nil : length)
                    .frame(maxWidth: horizontal ? nil : .infinity, maxHeight: horizontal ? .infinity : nil, alignment: .topLeading).clipped()
                if !isFirstCollapsed {
                ZStack {
                    Rectangle().fill(Color.gray.opacity(0.55))
                        .frame(width: horizontal ? 1 : nil, height: horizontal ? nil : 1)
                    ConsoleResizeGrip(axis: axis)
                }
                .frame(width: horizontal ? ConsoleSplitGeometry.handleThickness : nil, height: horizontal ? nil : ConsoleSplitGeometry.handleThickness)
                .contentShape(Rectangle())
                .onHover { hovering in
                    if hovering { (horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set() }
                    else { NSCursor.arrow.set() }
                }
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(coordinateID))
                    .onChanged { value in
                        if dragStart == nil { dragStart = length }
                        let translation = horizontal ? value.translation.width : value.translation.height
                        liveFraction = ConsoleSplitGeometry.firstLength(total: total,
                            fraction: ((dragStart ?? length) + translation) / available,
                            firstMinimum: firstMinimum, secondMinimum: secondMinimum) / available
                    }
                    .onEnded { _ in
                        if let liveFraction { fraction = liveFraction }
                        dragStart = nil; liveFraction = nil
                    })
                .onTapGesture(count: 2) { fraction = defaultFraction; liveFraction = nil }
                .accessibilityElement()
                .accessibilityLabel(label)
                .accessibilityValue("First pane \(Int(length / available * 100)) percent")
                .accessibilityAdjustableAction { direction in
                    fraction = ConsoleSplitGeometry.firstLength(total: total,
                        fraction: (length + (direction == .increment ? 24 : -24)) / available,
                        firstMinimum: firstMinimum, secondMinimum: secondMinimum) / available
                }
                .help("\(label). Drag to resize for this session. Double-click to reset.")
                }
                second(max(0, total - handleThickness - length))
                    .frame(width: horizontal ? max(0, total - handleThickness - length) : nil,
                           height: horizontal ? nil : max(0, total - handleThickness - length))
                    .frame(maxWidth: horizontal ? nil : .infinity, maxHeight: horizontal ? .infinity : nil, alignment: .topLeading).clipped()
            }.coordinateSpace(name: coordinateID)
            .onReceive(NotificationCenter.default.publisher(for: ConsoleLayoutPreferences.resetNotification)) { _ in
                fraction = defaultFraction; dragStart = nil; liveFraction = nil
            }
        }
    }
}

/// Static glow makes resizing discoverable without adding playback animation work.
struct ConsoleResizeGrip: View {
    let axis: Axis
    var diagonal = false
    var body: some View {
        let horizontal = axis == .horizontal
        Image(systemName: diagonal ? "arrow.up.left.and.arrow.down.right" : horizontal ? "arrow.left.and.right" : "arrow.up.and.down")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(Color.forestCanvas)
            .frame(width: diagonal ? 28 : horizontal ? 22 : 56,
                   height: diagonal ? 28 : horizontal ? 56 : 22)
            .background(Color.mintGlow, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.8), lineWidth: 1.5))
            .shadow(color: .mintGlow.opacity(0.5), radius: 5)
            .shadow(color: .mintGlow.opacity(0.2), radius: 10)
    }
}
