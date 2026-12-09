import SwiftUI

struct ParticipationBadge: View {
    static let summarySize: CGFloat = 20
    static let seatSize = summarySize / 2
    let status: ParticipationStatus
    var size: CGFloat = 22
    var registeredGlow = false

    private var color: Color {
        switch status {
        case .prospective: return Color(red: 0.49, green: 0, blue: 1)
        case .confirmed: return Color(red: 0, green: 0.9, blue: 0)
        case .proven: return Color(red: 1, green: 0.73, blue: 0)
        case .unrecorded: return .gray
        }
    }
    private var symbol: String {
        switch status {
        case .prospective: return "plus"
        case .confirmed: return "checkmark"
        case .proven: return "star.fill"
        case .unrecorded: return "minus"
        }
    }
    var body: some View {
        Image(systemName: symbol).font(.system(size: size * 0.58, weight: .black))
            .foregroundStyle(.black).frame(width: size, height: size)
            .background(color, in: Circle())
            .shadow(color: registeredGlow && (status == .confirmed || status == .proven) ? .mintGlow.opacity(0.95) : .clear, radius: 4)
            .shadow(color: registeredGlow && (status == .confirmed || status == .proven) ? .mintGlow.opacity(0.65) : .clear, radius: 9)
            .accessibilityLabel(status.label).help(status.explanation)
    }
}

struct ParticipationLegend: View {
    var body: some View {
        HStack(spacing: 18) {
            Text("Registration status").font(.caption.bold())
            ForEach([ParticipationStatus.prospective, .confirmed, .proven]) { status in
                HStack(spacing: 6) {
                    ParticipationBadge(status: status)
                    Text(status.label).font(.caption)
                }.help(status.explanation)
            }
            Spacer()
            Text("Human-recorded · not live connection or cue readiness").font(.caption2).foregroundStyle(.secondary)
        }
    }
}

struct SuppliedPhonesView: View {
    @ObservedObject var participation: ParticipationRegistry
    var body: some View {
        HStack(spacing: 12) {
            Spacer()
            HStack(spacing: 10) {
                participationTotal("Prospective", count: participation.prospectiveCount, status: .prospective)
                participationTotal("Registered", count: participation.registeredCount, status: .confirmed)
                participationTotal("Proven", count: participation.provenCount, status: .proven)
            }
            .padding(.trailing, 8)
        }.padding(.horizontal, 24).padding(.vertical, 8)
    }

    private func participationTotal(_ title: String, count: Int, status: ParticipationStatus) -> some View {
        HStack(spacing: 4) {
            ParticipationBadge(status: status, size: ParticipationBadge.summarySize)
            Text("\(count) \(title)").font(.caption.bold())
        }
        .accessibilityLabel("\(count) \(title.lowercased()) participants")
    }
}
