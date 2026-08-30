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


struct TimelineInputMonitor: NSViewRepresentable {
    let onZoom: (_ delta: Double, _ precise: Bool) -> Void
    let onPan: (_ delta: Double, _ precise: Bool) -> Void
    let onMagnify: (_ magnification: Double) -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        update(nsView)
    }

    private func update(_ view: MonitorView) {
        view.onZoom = onZoom
        view.onPan = onPan
        view.onMagnify = onMagnify
    }

    final class MonitorView: NSView {
        var onZoom: ((Double, Bool) -> Void)?
        var onPan: ((Double, Bool) -> Void)?
        var onMagnify: ((Double) -> Void)?
        private var scrollMonitor: Any?
        private var magnifyMonitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitors()
            guard window != nil else { return }
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, event.window === window, contains(event) else { return event }
                let precise = event.hasPreciseScrollingDeltas
                let horizontal = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) * 0.35
                if horizontal || (!precise && event.modifierFlags.contains(.shift)) {
                    let delta = horizontal ? event.scrollingDeltaX : event.scrollingDeltaY
                    if abs(delta) > 0.001 { onPan?(Double(delta), precise) }
                } else if abs(event.scrollingDeltaY) > 0.001 {
                    onZoom?(-Double(event.scrollingDeltaY), precise)
                }
                return nil
            }
            magnifyMonitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { [weak self] event in
                guard let self, event.window === window, contains(event) else { return event }
                onMagnify?(Double(event.magnification))
                return nil
            }
        }

        private func contains(_ event: NSEvent) -> Bool {
            bounds.contains(convert(event.locationInWindow, from: nil))
        }

        private func removeMonitors() {
            if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
            if let magnifyMonitor { NSEvent.removeMonitor(magnifyMonitor) }
            scrollMonitor = nil
            magnifyMonitor = nil
        }
    }
}

struct WorkspaceSplitHandle: View {
    let dragAxis: Axis
    let onDrag: ((CGFloat) -> Void)?
    @State private var initialTranslation: CGFloat = 0

    init(
        dragAxis: Axis = .vertical,
        onDrag: ((CGFloat) -> Void)? = nil
    ) {
        self.dragAxis = dragAxis
        self.onDrag = onDrag
    }

    var body: some View {
        ZStack {
            Color.clear
            Capsule()
                .fill(Color(nsColor: .separatorColor).opacity(0.8))
                .frame(
                    width: dragAxis == .vertical ? 44 : 4,
                    height: dragAxis == .vertical ? 4 : 44
                )
        }
        .frame(
            width: dragAxis == .horizontal ? 12 : nil,
            height: dragAxis == .vertical ? 12 : nil
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            guard onDrag != nil else { return }
            if hovering {
                (dragAxis == .vertical ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let translation = dragAxis == .vertical
                        ? value.translation.height
                        : value.translation.width
                    onDrag?(translation - initialTranslation)
                    initialTranslation = translation
                }
                .onEnded { _ in initialTranslation = 0 }
        )
        .accessibilityLabel(
            dragAxis == .vertical
                ? "调整上下窗格高度"
                : "调整左右窗格宽度"
        )
    }
}

struct SplitViewAutosaveConfigurator: NSViewRepresentable {
    let name: String

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.name = name
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.name = name
        nsView.configure()
    }

    final class ProbeView: NSView {
        var name = ""

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configure()
        }

        func configure() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var candidate = superview
                while let view = candidate {
                    if let splitView = view as? NSSplitView {
                        splitView.autosaveName = name
                        return
                    }
                    candidate = view.superview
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
        .font(.system(size: 10, design: .monospaced))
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
            let plotInset = min(5, width / 2)
            let plotWidth = max(width - plotInset * 2, 1)
            let startX = x(for: visibleStart, plotInset: plotInset, plotWidth: plotWidth)
            let endX = x(for: visibleEnd, plotInset: plotInset, plotWidth: plotWidth)
            let playheadX = x(for: playhead, plotInset: plotInset, plotWidth: plotWidth)
            let selectionStartX = x(for: selectionStart, plotInset: plotInset, plotWidth: plotWidth)
            let selectionEndX = x(for: selectionEnd, plotInset: plotInset, plotWidth: plotWidth)
            ZStack {
                Canvas { context, size in
                    drawWaveform(context: context, size: size, plotInset: plotInset)
                    let selectionRect = CGRect(
                        x: min(selectionStartX, selectionEndX),
                        y: size.height - 3,
                        width: abs(selectionEndX - selectionStartX),
                        height: 3
                    )
                    context.fill(Path(selectionRect), with: .color(accent))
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
                RoundedRectangle(cornerRadius: 3)
                    .fill(accent)
                    .frame(width: 8, height: 18)
                    .position(x: startX, y: geometry.size.height / 2)
                RoundedRectangle(cornerRadius: 3)
                    .fill(accent)
                    .frame(width: 8, height: 18)
                    .position(x: endX, y: geometry.size.height / 2)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if dragMode == nil {
                            initialRange = visibleStart...visibleEnd
                            let leadingDistance = abs(value.startLocation.x - startX)
                            let trailingDistance = abs(value.startLocation.x - endX)
                            if min(leadingDistance, trailingDistance) <= 14 {
                                dragMode = leadingDistance <= trailingDistance ? .leading : .trailing
                            } else {
                                dragMode = .window
                            }
                        }
                        updateDrag(value, plotWidth: plotWidth)
                    }
                    .onEnded { _ in dragMode = nil }
            )
        }
        .frame(height: 38)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.45), in: .rect(cornerRadius: 10))
        .accessibilityLabel("整体波形与细节视窗")
        .accessibilityHint("拖动窗口移动细节范围，拖动两端把手调整范围")
    }

    private func drawWaveform(context: GraphicsContext, size: CGSize, plotInset: CGFloat) {
        let mid = size.height / 2
        let plotWidth = max(size.width - plotInset * 2, 1)
        guard !samples.isEmpty else {
            var line = Path()
            line.move(to: CGPoint(x: 0, y: mid))
            line.addLine(to: CGPoint(x: size.width, y: mid))
            context.stroke(line, with: .color(.secondary.opacity(0.4)), lineWidth: 1)
            return
        }
        var path = Path()
        for (index, sample) in samples.enumerated() {
            let x = plotInset + plotWidth * CGFloat(index) / CGFloat(max(samples.count - 1, 1))
            let amplitude = max(1, CGFloat(sample) * (mid - 4))
            let point = CGPoint(x: x, y: mid - amplitude)
            index == 0 ? path.move(to: point) : path.addLine(to: point)
        }
        for (index, sample) in samples.enumerated().reversed() {
            let x = plotInset + plotWidth * CGFloat(index) / CGFloat(max(samples.count - 1, 1))
            let amplitude = max(1, CGFloat(sample) * (mid - 4))
            path.addLine(to: CGPoint(x: x, y: mid + amplitude))
        }
        path.closeSubpath()
        context.fill(path, with: .color(accent.opacity(0.5)))
    }

    private func updateDrag(_ value: DragGesture.Value, plotWidth: CGFloat) {
        guard duration > 0, let dragMode else { return }
        let secondsPerPoint = duration / Double(plotWidth)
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

    private func x(for seconds: Double, plotInset: CGFloat, plotWidth: CGFloat) -> CGFloat {
        guard duration > 0 else { return plotInset }
        return plotInset + plotWidth * CGFloat(min(max(seconds / duration, 0), 1))
    }
}
