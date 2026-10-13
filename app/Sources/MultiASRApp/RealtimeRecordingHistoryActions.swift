import AppKit
import SwiftUI

struct RealtimeRecordingHistoryActions: View {
    let session: RealtimeSessionSummary
    @ObservedObject var realtime: RealtimeViewModel
    @ObservedObject var preferences: AppPreferences

    var body: some View {
        if let recording = session.recording {
            VStack(alignment: .leading, spacing: 6) {
                Text("\(recording.statusText) · \(recording.sampleRate, specifier: "%.0f")Hz · \(recording.channelCount)声道")
                    .font(.caption).foregroundStyle(.secondary)
                if let message = recording.conversionError {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    Button("在Finder中显示", systemImage: "folder") {
                        if let url = recording.preferredFileURL {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    }
                    .disabled(recording.preferredFileURL == nil)
                    if realtime.convertingRecordingSessionID == session.id {
                        ProgressView().controlSize(.small)
                        Button("取消转换", role: .cancel) { realtime.cancelRecordingConversion() }
                    } else {
                        Button("转换为\(preferences.realtimeRecordingFormat.uppercased())", systemImage: "arrow.triangle.2.circlepath") {
                            realtime.convertRecording(sessionID: session.id, format: preferences.realtimeRecordingFormat)
                        }
                        .disabled(!realtime.canConvertRecordings || recording.preferredFileURL == nil)
                    }
                }
                .buttonStyle(.bordered).controlSize(.small)
            }
        } else {
            Text("此历史会话没有保存录音文件。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
