import SwiftUI
import DolmetscherCore

extension Color {
    init(rgb: (Double, Double, Double), opacity: Double = 1.0) {
        self.init(.sRGB, red: rgb.0 / 255.0, green: rgb.1 / 255.0, blue: rgb.2 / 255.0, opacity: opacity)
    }
}

struct LevelMeterView: View {
    let level: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.13))
                Capsule()
                    .fill(Color(rgb: (34, 197, 94)))
                    .frame(width: min(geometry.size.width, max(0, level * 14.0) * geometry.size.width))
            }
        }
        .frame(width: 46, height: 4)
    }
}

struct OverlayView: View {
    @ObservedObject var model: AppModel

    private var statusColor: Color {
        switch model.pipelineState {
        case .transmitting: return Color(rgb: (34, 197, 94))
        case .monitoringDiscord: return Color(rgb: (56, 189, 248))
        case .connecting, .reconnecting, .waitingForDiscord: return Color(rgb: (245, 158, 11))
        case .paused: return Color(rgb: (96, 165, 250))
        case .error, .limitReached: return Color(rgb: (239, 68, 68))
        case .idle: return Color(rgb: (148, 163, 184))
        }
    }

    private var statusBadge: String {
        switch model.pipelineState {
        case .transmitting, .monitoringDiscord:
            return model.statusDetail.uppercased()
        case .connecting, .reconnecting, .waitingForDiscord:
            return model.statusDetail.uppercased()
        case .paused:
            return "PAUSED · NO AUDIO TRANSMITTED"
        case .limitReached, .error:
            return model.statusDetail.uppercased()
        case .idle:
            return "IDLE · NO AUDIO TRANSMITTED"
        }
    }

    private var showMeter: Bool {
        model.pipelineState == .transmitting || model.pipelineState == .monitoringDiscord
    }

    private var germanDisplay: String {
        if model.germanText.isEmpty && model.turkishText.isEmpty {
            return "Listening to Discord... · Hold Option to move/resize · ⌥T hide · ⌥S pause"
        }
        return model.germanText
    }

    private var germanColor: Color {
        if model.germanText.isEmpty && model.turkishText.isEmpty {
            return Color(rgb: (148, 163, 184))
        }
        return model.germanIsPartial ? Color(rgb: (203, 213, 225)) : Color(rgb: (248, 250, 252))
    }

    private var isInteractive: Bool {
        model.overlayUnlocked || model.overlayOptionHeld
    }

    private var cardBorderColor: Color {
        isInteractive ? Color(rgb: (96, 165, 250), opacity: 0.82) : Color.white.opacity(0.15)
    }

    private var interactionHint: String? {
        if model.overlayUnlocked {
            return "UNLOCKED · Drag to move/resize · ⌥⇧T to lock"
        }
        if model.overlayOptionHeld {
            return "OPTION HELD · Drag to move · Edges to resize"
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(statusBadge)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(rgb: (203, 213, 225)))
                    .lineLimit(1)
                if showMeter {
                    LevelMeterView(level: model.audioLevel)
                }
                Spacer(minLength: 8)
                if let interactionHint = interactionHint {
                    Text(interactionHint)
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(rgb: (147, 197, 253)))
                        .lineLimit(1)
                }
                Text(String(format: "$%.2f / $%.2f", model.spendUsd, model.limitUsd))
                    .font(.system(size: 11))
                    .foregroundColor(Color(rgb: (148, 163, 184)))
                    .lineLimit(1)
            }

            Text(germanDisplay)
                .font(.system(size: max(11.0, model.fontSize - 2.0)))
                .foregroundColor(germanColor)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(model.turkishText)
                .font(.system(size: model.fontSize, weight: .semibold))
                .foregroundColor(Color(rgb: (253, 230, 138)))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(EdgeInsets(top: 10, leading: 16, bottom: 12, trailing: 16))
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(rgb: (14, 17, 22), opacity: 0.90))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(cardBorderColor, lineWidth: isInteractive ? 1.5 : 1.0)
                )
        )
        .padding(4)
        .opacity(model.overlayOpacity)
    }
}
