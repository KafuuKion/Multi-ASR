import SwiftUI

struct ModelSelectionControls: View {
    @Binding var mode: ModelSelectionMode
    @Binding var manualModelID: String
    let models: [ASRModel]
    let usage: ModelSelectionUsage
    let pressure: ModelMemoryPressureLevel
    var disabled = false

    private var result: ModelSelectionPolicy.SelectionResult {
        ModelSelectionPolicy.resolve(mode: mode, models: models, usage: usage, pressure: pressure, manualModelID: manualModelID)
    }

    private var manualModels: [ASRModel] {
        models.filter { $0.kind == "asr" && (usage == .file || $0.supportsStreaming) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("模型档位", selection: $mode) {
                ForEach(ModelSelectionMode.allCases) { choice in
                    Text(choice.label).tag(choice)
                }
            }
            .disabled(disabled)

            if mode == .manual {
                Picker("实际模型", selection: $manualModelID) {
                    if !manualModels.contains(where: { $0.id == manualModelID }) {
                        Text("请选择实际模型").tag(manualModelID)
                    }
                    ForEach(manualModels) { model in
                        Text(manualLabel(model)).tag(model.id)
                    }
                }
                .disabled(disabled)
            } else if let modelID = result.modelID,
                      let model = models.first(where: { $0.id == modelID }) {
                LabeledContent("实际模型", value: model.displayName)
                    .font(.caption)
            }

            if let reason = result.reason {
                Label(reason, systemImage: result.availability == .available ? "info.circle" : "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(result.availability == .available ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let modelID = result.modelID,
               let model = models.first(where: { $0.id == modelID }),
               model.validationState == "smoke_passed" {
                Text("已通过短样本流程验证；目标语言准确率待验收。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func manualLabel(_ model: ASRModel) -> String {
        let state = !model.isAvailable ? "未下载" : (!ModelSelectionPolicy.isVerified(model) || !model.enabled ? "需确认使用" : "本地可用")
        return "\(model.displayName) · \(state)"
    }
}
