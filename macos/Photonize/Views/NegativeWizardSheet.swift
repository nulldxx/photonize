import SwiftUI
import AppKit

/// The macOS analogue of `NegativeWizardDialog.xaml`: the picture with its crop on the
/// left, the controls on the right, and the frames to step through along the top.
struct NegativeWizardSheet: View {
    @ObservedObject var model: NegativeWizardModel
    @State private var confirmsUnchecked = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                picture
                Divider()
                ScrollView { controls }
                    .frame(width: 270)
                    .disabled(!model.isReady)
            }
            Divider()
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        // The answer must come from a button, or the caller would never hear back.
        .interactiveDismissDisabled()
        .task { await model.start() }
        .alert("Crops Not Checked", isPresented: $confirmsUnchecked) {
            Button("Convert Anyway") { model.convert() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(model.uncheckedCount) frame\(model.uncheckedCount == 1 ? " has" : "s have") a crop that was hard to find and has not been checked.")
        }
    }

    /// As large as is useful, without outgrowing a small laptop screen.
    private static var size: CGSize {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        return CGSize(
            width: Double(screen.width - 60).clamped(860, 1200),
            height: Double(screen.height - 90).clamped(560, 820))
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .font(.headline)
                Text(model.note)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .help(model.unreadable.prefix(15).joined(separator: "\n"))
            }
            Spacer()
            Button { model.show(model.index - 1) } label: { Label("Previous", systemImage: "chevron.left") }
                .disabled(!model.canGoBack)
                .keyboardShortcut("[", modifiers: .command)
                .help("Previous frame (⌘[)")
            Button { model.show(model.index + 1) } label: { Label("Next", systemImage: "chevron.right") }
                .disabled(!model.canGoForward)
                .keyboardShortcut("]", modifiers: .command)
                .help("Next frame (⌘])")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var picture: some View {
        ZStack {
            Color(white: 0.08)
            CropCanvas(
                picture: model.picture,
                crop: model.viewCrop,
                isPicking: model.isPickingBase,
                onCropChanged: model.setViewCrop,
                onPointPicked: model.pickBase
            )
            .padding(16)

            if let text = model.busyText {
                Text(text)
                    .foregroundColor(.gray)
                    .multilineTextAlignment(.center)
                    .padding(40)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Film").font(.headline)
            Picker("Film", selection: binding(\.film)) {
                Text("Black & white").tag(FilmType.blackAndWhite)
                Text("Colour").tag(FilmType.colour)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Toggle(isOn: $model.isPickingBase) {
                Label("Pick film base", systemImage: "eyedropper").frame(maxWidth: .infinity)
            }
            .toggleStyle(.button)
            .help("Then click a clear, unexposed part of the film, such as the gap between frames. It becomes black, and its colour is removed from the whole picture.")

            Text("Tone").font(.headline).padding(.top, 10)
            slider("Exposure", \.exposure, help: "Brightens or darkens the midtones.")
            slider("Contrast", \.contrast, help: "Strengthens or flattens the contrast.")
            slider("Whites", \.whites, help: "Moves the point that becomes pure white.")
            slider("Blacks", \.blacks, help: "Moves the point that becomes pure black.")
            if model.settings.film == .colour {
                slider("Warmth", \.warmth, help: "Bluer to the left, warmer to the right.")
                slider("Tint", \.tint, help: "Greener to the left, more magenta to the right.")
            }

            Text("Turn").font(.headline).padding(.top, 10)
            HStack {
                turnButton("Left", "rotate.left") { $0.rotatedAnticlockwise() }
                turnButton("Right", "rotate.right") { $0.rotatedClockwise() }
                turnButton("Flip", "arrow.left.and.right.righttriangle.left.righttriangle.right") { $0.flipped() }
                    .help("Mirrors the picture, for film photographed from the wrong side.")
            }

            Toggle("Show the negative", isOn: $model.showsNegative)
                .padding(.top, 10)
            Button { model.resetFrame() } label: { Text("Reset this frame").frame(maxWidth: .infinity) }

            Text("All frames").font(.headline).padding(.top, 10)
            Toggle("Include the crop", isOn: $model.appliesCrop)
                .help("Leave off when each frame was found automatically: scans are rarely lined up exactly alike.")
            Button { model.applyToAll() } label: { Text("Apply these settings to all").frame(maxWidth: .infinity) }
                .disabled(model.frames.count < 2)
                .help("Copies film type, tone and turning to every frame. Each keeps its own film base and automatic levels.")
        }
        .padding(16)
    }

    private var footer: some View {
        HStack {
            Text("Compressed DNGs are written to the \(NegativeConverter.outputFolderName) folder. The originals are not changed.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Spacer()
            Button("Cancel") { model.cancel() }
                .keyboardShortcut(.cancelAction)
            Button(model.frames.count > 1 ? "Convert \(model.frames.count) Frames" : "Convert") {
                if model.uncheckedCount > 0 {
                    confirmsUnchecked = true
                } else {
                    model.convert()
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!model.isReady)
        }
        .padding(16)
    }

    private func turnButton(
        _ title: String, _ symbol: String, _ change: @escaping (PictureOrientation) -> PictureOrientation
    ) -> some View {
        Button { model.turn(change) } label: {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity)
        }
    }

    private func slider(_ title: String, _ value: WritableKeyPath<NegativeSettings, Double>, help: String) -> some View {
        HStack {
            Text(title).frame(width: 62, alignment: .leading)
            ToneSlider(title: title, value: binding(value))
        }
        .help(help + " Double-click to reset.")
    }

    private func binding<Value>(_ path: WritableKeyPath<NegativeSettings, Value>) -> Binding<Value> {
        Binding(
            get: { model.settings[keyPath: path] },
            set: { value in model.edit { $0[keyPath: path] = value } })
    }
}

/// A slider from -1 to 1 that goes back to 0 on a double-click. SwiftUI's own never sees
/// the clicks, because the control underneath tracks the mouse itself.
private struct ToneSlider: NSViewRepresentable {
    let title: String
    @Binding var value: Double

    final class ResettingSlider: NSSlider {
        override func mouseDown(with event: NSEvent) {
            guard event.clickCount == 2, isEnabled else { return super.mouseDown(with: event) }
            doubleValue = 0
            sendAction(action, to: target)
        }
    }

    final class Coordinator: NSObject {
        var value: Binding<Double>
        init(_ value: Binding<Double>) { self.value = value }
        @objc func changed(_ sender: NSSlider) { value.wrappedValue = sender.doubleValue }
    }

    func makeCoordinator() -> Coordinator { Coordinator($value) }

    func makeNSView(context: Context) -> NSSlider {
        let slider = ResettingSlider()
        slider.minValue = -1
        slider.maxValue = 1
        slider.isContinuous = true
        slider.controlSize = .small
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.changed(_:))
        slider.setAccessibilityLabel(title)
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.value = $value
        slider.isEnabled = context.environment.isEnabled
        if slider.doubleValue != value { slider.doubleValue = value }
    }
}
