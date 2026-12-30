import SwiftUI

struct KeycapView: View {
    let label: String

    private var minimumWidth: CGFloat {
        switch label.count {
        case 0...1:
            return 26
        case 2...3:
            return 34
        default:
            return 56
        }
    }

    var body: some View {
        Text(label)
            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(0.92))
            .lineLimit(1)
            .allowsTightening(false)
            .fixedSize(horizontal: true, vertical: true)
            .padding(.horizontal, label.count == 1 ? 7 : 10)
            .frame(minWidth: minimumWidth, minHeight: 25)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.18))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
            )
            .fixedSize(horizontal: true, vertical: true)
            .layoutPriority(2)
    }
}
