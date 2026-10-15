import Foundation

enum ModelSelectionMode: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case lowMemory
    case balanced
    case highAccuracy
    case manual

    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: "自动"
        case .lowMemory: "低内存"
        case .balanced: "平衡"
        case .highAccuracy: "高精度"
        case .manual: "手动选择实际模型"
        }
    }
}

enum ModelSelectionUsage: Equatable, Sendable {
    case file
    case realtime
}

enum ModelMemoryPressureLevel: String, Sendable {
    case unknown
    case normal
    case warning
    case critical

    var isElevated: Bool { self == .warning || self == .critical }
}

enum ModelSelectionPolicy {
    static let defaultBalancedModelID = "qwen3-asr-0.6b-fp16"

    enum Availability: Equatable, Sendable {
        case available
        case unavailable
        case requiresConfirmation
    }

    struct SelectionResult: Equatable, Sendable {
        let modelID: String?
        let reason: String?
        let availability: Availability

        var canStart: Bool { availability == .available }
        var requiresConfirmation: Bool { availability == .requiresConfirmation }
    }

    static func resolve(
        mode: ModelSelectionMode,
        models: [ASRModel],
        usage: ModelSelectionUsage,
        pressure: ModelMemoryPressureLevel,
        manualModelID: String? = nil
    ) -> SelectionResult {
        if mode == .manual {
            return resolveManual(modelID: manualModelID, models: models, usage: usage, pressure: pressure)
        }

        let candidates: [ASRModel]
        switch mode {
        case .automatic, .balanced:
            candidates = models.filter { $0.id == defaultBalancedModelID }
        case .lowMemory:
            candidates = models.filter { $0.roles.contains("low-memory") }
        case .highAccuracy:
            candidates = models.filter { $0.roles.contains("high-accuracy") }
        case .manual:
            candidates = []
        }

        if mode == .highAccuracy, pressure.isElevated {
            return unavailable("系统报告内存压力偏高，不能启动高精度模型。请改用自动或平衡档。")
        }
        let available = candidates.filter {
            $0.kind == "asr" && $0.isAvailable && $0.enabled && isVerified($0)
                && (usage == .file || $0.supportsStreaming)
        }.sorted { $0.id < $1.id }

        guard let model = available.first else {
            switch mode {
            case .lowMemory:
                return unavailable("低内存档尚无本地可用且已验证的模型。0.6B 8-bit的权重来源、质量和内存仍待验证；暂可使用平衡档。")
            case .highAccuracy:
                return unavailable("高精度档尚无本地可用且已验证的模型。1.7B仍未验证；下载后可手动选择并确认使用风险。")
            case .automatic, .balanced:
                if let candidate = candidates.first, candidate.isAvailable,
                   usage == .realtime, !candidate.supportsStreaming {
                    return unavailable("当前0.6B FP16模型不支持实时转录。请选择支持实时的已验证模型。")
                }
                return unavailable("请先下载并验证Qwen3-ASR-0.6B FP16；自动和平衡档不会改用未验证模型。")
            case .manual:
                return unavailable("请选择实际模型。")
            }
        }

        if isHighAccuracy(model), pressure.isElevated {
            return unavailable("系统报告内存压力偏高，不能启动高精度模型。请改用自动或平衡档。")
        }
        if isHighAccuracy(model), pressure == .unknown {
            return SelectionResult(modelID: model.id, reason: "尚未获取系统内存压力。此模型资源需求较高，开始前需明确确认。", availability: .requiresConfirmation)
        }
        let reason: String?
        if mode == .automatic {
            reason = pressure.isElevated
                ? "系统报告内存压力偏高，自动保留已验证的0.6B FP16，不升级模型。"
                : "自动使用已验证的0.6B FP16；取得本机内存实测前不自动升级。"
        } else {
            reason = nil
        }
        return SelectionResult(modelID: model.id, reason: reason, availability: .available)
    }

    static func launchBlockReason(modelID: String, models: [ASRModel], pressure: ModelMemoryPressureLevel) -> String? {
        guard pressure.isElevated else { return nil }
        let highAccuracy = modelID.hasPrefix("qwen3-asr-1.7b") || models.contains { $0.id == modelID && isHighAccuracy($0) }
        return highAccuracy ? "系统内存压力已升高，本次高精度任务未启动。请改用自动或平衡档。" : nil
    }

    static func isVerified(_ model: ASRModel) -> Bool {
        // Only catalog states with defined successful validation semantics can enter a preset.
        ["smoke_passed", "target_language_passed"].contains(model.validationState)
    }

    static func isHighAccuracy(_ model: ASRModel) -> Bool {
        model.roles.contains("high-accuracy") || model.id.hasPrefix("qwen3-asr-1.7b")
    }

    private static func resolveManual(
        modelID: String?,
        models: [ASRModel],
        usage: ModelSelectionUsage,
        pressure: ModelMemoryPressureLevel
    ) -> SelectionResult {
        guard let modelID, let model = models.first(where: { $0.id == modelID }) else {
            return unavailable("请选择模型目录中的实际模型。")
        }
        guard model.kind == "asr" else { return unavailable("所选模型不是语音识别模型。") }
        guard model.isAvailable else { return unavailable("所选模型尚未完整下载。请在模型管理中完成下载。") }
        guard usage == .file || model.supportsStreaming else {
            return unavailable("所选模型不支持实时转录。")
        }
        if isHighAccuracy(model), pressure.isElevated {
            return unavailable("系统报告内存压力偏高，不能启动此高精度模型。请改用自动或平衡档。")
        }
        if !isVerified(model) || !model.enabled {
            return SelectionResult(modelID: model.id, reason: "此模型尚未通过项目验证或未启用，识别质量和资源占用没有保证。确认后仅用于本次任务。", availability: .requiresConfirmation)
        }
        if isHighAccuracy(model), pressure == .unknown {
            return SelectionResult(modelID: model.id, reason: "尚未获取系统内存压力。此模型资源需求较高，开始前需明确确认。", availability: .requiresConfirmation)
        }
        return SelectionResult(modelID: model.id, reason: nil, availability: .available)
    }

    private static func unavailable(_ reason: String) -> SelectionResult {
        SelectionResult(modelID: nil, reason: reason, availability: .unavailable)
    }
}
