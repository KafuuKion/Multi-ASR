import AppKit
import SwiftUI

@MainActor
final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private let popover = NSPopover()

    init<Content: View>(content: Content) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        if let button = statusItem.button {
            button.image = NSImage(
                systemSymbolName: "waveform.badge.mic",
                accessibilityDescription: "Multi-ASR"
            ) ?? NSImage(
                systemSymbolName: "waveform",
                accessibilityDescription: "Multi-ASR"
            )
            button.imagePosition = .imageOnly
            button.toolTip = "Multi-ASR 实时转录"
            button.target = self
            button.action = #selector(togglePopover)
        }
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 360, height: 430)
        popover.contentViewController = NSHostingController(rootView: content)
    }

    @objc func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = statusItem.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func closePopover() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }
}

struct MenuBarPanelView: View {
    @ObservedObject var realtime: RealtimeViewModel
    @ObservedObject var fileViewModel: AppViewModel
    @ObservedObject var memoryPressure: MemoryPressureMonitor
    @ObservedObject var preferences: AppPreferences
    let openMainWindow: () -> Void
    @State private var showingModelConfirmation = false
    @State private var pendingModelID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Multi-ASR").font(.headline)
                    Text(realtime.state.label).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Circle()
                    .fill(realtime.state == .listening ? Color.red : Color.secondary.opacity(0.35))
                    .frame(width: 9, height: 9)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("语言", value: realtime.detectedLanguage)
                    LabeledContent(
                        "模型",
                        value: fileViewModel.models.first(where: { $0.id == realtime.modelSelection.modelID })?.displayName
                            ?? "当前档位不可用"
                    )
                    LabeledContent("内存压力", value: memoryPressure.label)
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let reason = realtime.modelSelection.reason {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
            if let message = realtime.errorMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
                Button("关闭提示") { realtime.dismissError() }
            }
            if realtime.hasPendingArchive {
                Text(realtime.pendingArchiveMessage).font(.caption).foregroundStyle(.orange)
                Button(realtime.isRetryingArchive ? "正在保存" : "重试保存") {
                    Task { await realtime.retryPendingArchive() }
                }
                .disabled(realtime.isRetryingArchive || realtime.isSessionActive)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("最近转录").font(.caption.bold())
                Text(realtime.latestText.isEmpty ? "尚无实时转录文字" : realtime.latestText)
                    .font(.body)
                    .foregroundStyle(realtime.latestText.isEmpty ? .secondary : .primary)
                    .lineLimit(6)
                    .frame(maxWidth: .infinity, minHeight: 86, alignment: .topLeading)
                    .padding(10)
                    .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 10))
            }

            HStack {
                if realtime.state == .listening {
                    Button("暂停", systemImage: "pause.fill") { realtime.pause() }
                    Button("停止", systemImage: "stop.fill") { realtime.stop() }
                } else if realtime.state == .paused {
                    Button("继续", systemImage: "play.fill") { realtime.resume() }
                    Button("停止", systemImage: "stop.fill") { realtime.stop() }
                } else if realtime.isSessionActive {
                    Button("停止", systemImage: "stop.fill") { realtime.stop() }
                } else {
                    Button("开始实时转录", systemImage: "mic.fill") {
                        if realtime.modelSelection.requiresConfirmation {
                            pendingModelID = realtime.modelSelection.modelID
                            showingModelConfirmation = true
                        } else { realtime.start() }
                    }
                        .buttonStyle(.borderedProminent)
                        .tint(preferences.controlTint)
                        .disabled(!realtime.canStart)
                }
                Spacer()
            }

            Divider()
            Button("打开主窗口", systemImage: "macwindow") { openMainWindow() }
                .buttonStyle(.plain)
        }
        .padding(16)
        .frame(width: 340)
        .tint(preferences.controlTint)
        .confirmationDialog("确认本次使用此模型？", isPresented: $showingModelConfirmation, titleVisibility: .visible) {
            Button("确认并开始") { realtime.start(confirmedModelID: pendingModelID); pendingModelID = nil }
            Button("取消", role: .cancel) { pendingModelID = nil }
        } message: { Text(realtime.modelSelection.reason ?? "此模型需要明确确认。") }
    }
}
