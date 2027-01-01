import SwiftUI

/// Vector brand mark featuring three cascading isometric glass panes.
struct VoketBrandMarkView: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.98, green: 0.985, blue: 0.995),
                            Color(red: 0.91, green: 0.925, blue: 0.95),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.black.opacity(0.09), lineWidth: 0.7)
                )

            ZStack {
                IsometricPaneShape()
                    .fill(Color(red: 0.16, green: 0.18, blue: 0.21).opacity(0.88))
                    .frame(width: 22, height: 13)
                    .offset(x: -2.6, y: 4.8)

                IsometricPaneShape()
                    .fill(Color(red: 0.44, green: 0.48, blue: 0.53).opacity(0.72))
                    .overlay(IsometricPaneShape().stroke(Color.white.opacity(0.55), lineWidth: 0.6))
                    .frame(width: 22, height: 13)
                    .offset(x: 0, y: 0)

                IsometricPaneShape()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.92), Color(red: 0.86, green: 0.89, blue: 0.93).opacity(0.78)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(IsometricPaneShape().stroke(Color.white.opacity(0.95), lineWidth: 0.8))
                    .shadow(color: Color.black.opacity(0.10), radius: 1.5, x: 0, y: 1)
                    .frame(width: 22, height: 13)
                    .offset(x: 2.6, y: -4.8)
            }
        }
    }
}

private struct IsometricPaneShape: Shape {
    func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        let hw = rect.width * 0.48
        let hh = rect.height * 0.46
        let top = CGPoint(x: cx, y: cy - hh)
        let right = CGPoint(x: cx + hw, y: cy)
        let bottom = CGPoint(x: cx, y: cy + hh)
        let left = CGPoint(x: cx - hw, y: cy)

        var p = Path()
        p.move(to: CGPoint(x: (left.x + top.x) / 2, y: (left.y + top.y) / 2))
        p.addQuadCurve(to: CGPoint(x: (top.x + right.x) / 2, y: (top.y + right.y) / 2), control: top)
        p.addQuadCurve(to: CGPoint(x: (right.x + bottom.x) / 2, y: (right.y + bottom.y) / 2), control: right)
        p.addQuadCurve(to: CGPoint(x: (bottom.x + left.x) / 2, y: (bottom.y + left.y) / 2), control: bottom)
        p.addQuadCurve(to: CGPoint(x: (left.x + top.x) / 2, y: (left.y + top.y) / 2), control: left)
        p.closeSubpath()
        return p
    }
}
