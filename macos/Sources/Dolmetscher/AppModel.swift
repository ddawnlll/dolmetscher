import Combine
import Foundation
import DolmetscherCore

final class AppModel: ObservableObject {
    @Published var pipelineState: PipelineState = .idle
    @Published var statusDetail: String = "Ready"
    @Published var germanText: String = ""
    @Published var germanIsPartial: Bool = false
    @Published var turkishText: String = ""
    @Published var spendUsd: Double = 0.0
    @Published var limitUsd: Double = 1.0
    @Published var audioLevel: Double = 0.0
    @Published var overlayVisible: Bool = true
    @Published var overlayUnlocked: Bool = false
    @Published var overlayOptionHeld: Bool = false
    @Published var fontSize: Double = 22.0
    @Published var overlayOpacity: Double = 0.88

    func applySettings(_ settings: AppSettings) {
        fontSize = settings.fontSize
        overlayOpacity = settings.overlayOpacity
        limitUsd = settings.sessionSpendLimitUsd
    }

    func applySubtitle(_ update: SubtitleUpdate) {
        germanText = update.germanText
        germanIsPartial = update.isPartial
        turkishText = update.turkishText
    }
}
