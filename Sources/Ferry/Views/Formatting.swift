import Foundation
import SwiftUI

enum Fmt {
    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static func speed(_ bps: Double) -> String {
        bytes(Int64(bps)) + "/s"
    }

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .none; f.timeStyle = .short; return f
    }()
    private static let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; return f
    }()

    static func date(_ d: Date?) -> String {
        guard let d else { return "" }
        if Calendar.current.isDateInToday(d) { return "Today, " + timeFmt.string(from: d) }
        if Calendar.current.isDateInYesterday(d) { return "Yesterday, " + timeFmt.string(from: d) }
        return dateFmt.string(from: d)
    }

    static func time(_ d: Date) -> String { timeFmt.string(from: d) }
}

/// A chunky, colour-coded progress bar that's easy to read at a glance.
struct TransferBar: View {
    var fraction: Double
    var color: Color
    var indeterminate = false
    @State private var phase: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                if indeterminate {
                    Capsule()
                        .fill(color.opacity(0.7))
                        .frame(width: geo.size.width * 0.25)
                        .offset(x: (geo.size.width * 0.75) * phase)
                        .onAppear {
                            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { phase = 1 }
                        }
                } else {
                    Capsule()
                        .fill(LinearGradient(colors: [color.opacity(0.75), color], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(fraction > 0 ? 6 : 0, geo.size.width * fraction))
                        .animation(.easeOut(duration: 0.2), value: fraction)
                }
            }
        }
        .frame(height: 8)
        .clipShape(Capsule())
    }
}
