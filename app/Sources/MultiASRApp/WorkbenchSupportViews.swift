import AppKit
import SwiftUI

struct ScrollWheelMonitor: NSViewRepresentable {
    let onScroll: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.onScroll = onScroll
    }

    final class MonitorView: NSView {
        var onScroll: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            } else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                    guard let self, event.window === window else { return event }
                    let location = convert(event.locationInWindow, from: nil)
                    if bounds.contains(location), abs(event.scrollingDeltaY) > 0.1 {
                        onScroll?()
                    }
                    return event
                }
            }
        }
    }
}

struct BoundaryTimestampEditor: View {
    let startSeconds: Double?
    let endSeconds: Double?
    let placeholder: String
    let onCommit: (Double, Double) -> Void

    @State private var startText: String
    @State private var endText: String

    init(
        startSeconds: Double?,
        endSeconds: Double?,
        placeholder: String,
        onCommit: @escaping (Double, Double) -> Void
    ) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.placeholder = placeholder
        self.onCommit = onCommit
        _startText = State(initialValue: startSeconds.map { AppViewModel.formatTimestamp($0) } ?? "")
        _endText = State(initialValue: endSeconds.map { AppViewModel.formatTimestamp($0) } ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            TextField(placeholder, text: $startText)
            TextField(placeholder, text: $endText)
        }
        .textFieldStyle(.roundedBorder)
        .font(.caption2.monospacedDigit())
        .frame(width: 118)
        .onSubmit(performCommit)
        .onChange(of: startSeconds) { _, value in
            startText = value.map { AppViewModel.formatTimestamp($0) } ?? ""
        }
        .onChange(of: endSeconds) { _, value in
            endText = value.map { AppViewModel.formatTimestamp($0) } ?? ""
        }
    }

    private func performCommit() {
        guard let start = AppViewModel.parseTimestamp(startText),
              let end = AppViewModel.parseTimestamp(endText) else { return }
        onCommit(start, end)
    }
}

struct WaveformOverviewView: View {
    let samples: [Double]
    let duration: Double
    let visibleStart: Double
    let visibleEnd: Double
    let selectionStart: Double
    let selectionEnd: Double
    let playhead: Double
    let accent: Color
    let onVisibleRangeChange: (Double, Double) -> Void

    @State private var dragMode: DragMode?
    @State private var initialRange: ClosedRange<Double> = 0...0

    private enum DragMode {
        case leading
        case window
        case trailing
    }

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let startX = x(for: visibleStart, width: width)
            let endX = x(for: visibleEnd, width: width)
            let handleInset = min(4, width / 2)
            let startHandleX = min(max(startX, handleInset), width - handleInset)
            let endHandleX = min(max(endX, handleInset), width - handleInset)
            let playheadX = x(for: playhead, width: width)
            let selectionStartX = x(for: selectionStart, width: width)
            let selectionEndX = x(for: selectionEnd, width: width)
            ZStack {
                Canvas { context, size in
                    drawWaveform(context: context, size: size)
                    let selectionRect = CGRect(
                        x: min(selectionStartX, selectionEndX),
                        y: size.height - 5,
                        width: abs(selectionEndX - selectionStartX),
                        height: 3
                    )
                    context.fill(Path(selectionRect), with: .color(.orange))
                    let viewport = CGRect(
                        x: min(startX, endX),
                        y: 2,
                        width: max(6, abs(endX - startX)),
                        height: size.height - 4
                    )
                    context.fill(Path(viewport), with: .color(accent.opacity(0.14)))
                    context.stroke(Path(viewport), with: .color(accent), lineWidth: 2)
                    if playheadX >= 0, playheadX <= size.width {
                        var line = Path()
                        line.move(to: CGPoint(x: playheadX, y: 0))
                        line.addLine(to: CGPoint(x: playheadX, y: size.height))
                        context.stroke(line, with: .color(.white), lineWidth: 1.5)
                    }
                }
                RoundedRectangle(cornerRadius: 4)
                    .fill(accent)
                    .frame(width: 8, height: 28)
                    .position(x: startHandleX, y: geometry.size.height / 2)
                RoundedRectangle(cornerRadius: 4)
                    .fill(accent)
                    .frame(width: 8, height: 28)
                    .position(x: endHandleX, y: geometry.size.height / 2)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if dragMode == nil {
                            initialRange = visibleStart...visibleEnd
                            if abs(value.startLocation.x - startHandleX) <= 12 {
                                dragMode = .leading
                            } else if abs(value.startLocation.x - endHandleX) <= 12 {
                                dragMode = .trailing
                            } else {
                                dragMode = .window
                            }
                        }
                        updateDrag(value, width: width)
                    }
                    .onEnded { _ in dragMode = nil }
            )
        }
        .frame(height: 38)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.45), in: .rect(cornerRadius: 10))
        .accessibilityLabel("整体波形与细节视窗")
        .accessibilityHint("拖动窗口移动细节范围，拖动两端把手调整范围")
    }

    private func drawWaveform(context: GraphicsContext, size: CGSize) {
        let mid = size.height / 2
        guard !samples.isEmpty else {
            var line = Path()
            line.move(to: CGPoint(x: 0, y: mid))
            line.addLine(to: CGPoint(x: size.width, y: mid))
            context.stroke(line, with: .color(.secondary.opacity(0.4)), lineWidth: 1)
            return
        }
        var path = Path()
        for (index, sample) in samples.enumerated() {
            let x = size.width * CGFloat(index) / CGFloat(max(samples.count - 1, 1))
            let amplitude = max(1, CGFloat(sample) * (mid - 4))
            let point = CGPoint(x: x, y: mid - amplitude)
            index == 0 ? path.move(to: point) : path.addLine(to: point)
        }
        for (index, sample) in samples.enumerated().reversed() {
            let x = size.width * CGFloat(index) / CGFloat(max(samples.count - 1, 1))
            let amplitude = max(1, CGFloat(sample) * (mid - 4))
            path.addLine(to: CGPoint(x: x, y: mid + amplitude))
        }
        path.closeSubpath()
        context.fill(path, with: .color(accent.opacity(0.5)))
    }

    private func updateDrag(_ value: DragGesture.Value, width: CGFloat) {
        guard duration > 0, let dragMode else { return }
        let secondsPerPoint = duration / Double(width)
        let delta = Double(value.translation.width) * secondsPerPoint
        let minimumWindow = min(duration, max(0.05, duration / 64))
        switch dragMode {
        case .leading:
            let start = min(max(0, initialRange.lowerBound + delta), initialRange.upperBound - minimumWindow)
            onVisibleRangeChange(start, initialRange.upperBound)
        case .trailing:
            let end = max(min(duration, initialRange.upperBound + delta), initialRange.lowerBound + minimumWindow)
            onVisibleRangeChange(initialRange.lowerBound, end)
        case .window:
            let window = initialRange.upperBound - initialRange.lowerBound
            let start = min(max(0, initialRange.lowerBound + delta), max(0, duration - window))
            onVisibleRangeChange(start, start + window)
        }
    }

    private func x(for seconds: Double, width: CGFloat) -> CGFloat {
        guard duration > 0 else { return 0 }
        return width * CGFloat(min(max(seconds / duration, 0), 1))
    }
}
