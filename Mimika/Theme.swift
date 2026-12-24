import SwiftUI

enum Palette {
    static let ink = Color(red: 0.098, green: 0.094, blue: 0.125)
    static let muted = Color(red: 0.361, green: 0.345, blue: 0.400)
    static let paper = Color(red: 0.965, green: 0.953, blue: 0.925)
    static let card = Color(red: 1.0, green: 0.996, blue: 0.980)
    static let line = Color(red: 0.894, green: 0.878, blue: 0.847)
    static let violet = Color(red: 0.459, green: 0.408, blue: 0.914)
    static let mint = Color(red: 0.725, green: 0.937, blue: 0.851)
    static let coral = Color(red: 1.0, green: 0.502, blue: 0.427)
}

struct Mark: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Palette.ink)
            RoundedRectangle(cornerRadius: 2)
                .fill(Palette.mint)
                .frame(width: 4, height: 14)
                .rotationEffect(.degrees(-30))
                .offset(x: -3, y: -1)
            RoundedRectangle(cornerRadius: 2)
                .fill(Palette.coral)
                .frame(width: 4, height: 10)
                .rotationEffect(.degrees(-30))
                .offset(x: 4, y: 2)
        }
        .frame(width: 28, height: 28)
        .accessibilityHidden(true)
    }
}

struct ScreenTitle: View {
    var text: String

    var body: some View {
        Text(text)
            .font(.system(size: 32, weight: .bold))
            .foregroundStyle(Palette.ink)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct PrimaryButton: View {
    var title: String
    var disabled = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(.borderedProminent)
        .tint(Palette.ink)
        .disabled(disabled)
    }
}

struct QuietButton: View {
    var title: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.bordered)
        .tint(Palette.ink)
    }
}

struct NoteCard: View {
    var text: String
    var tone: Color = Palette.mint

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(Palette.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(tone.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
    }
}
