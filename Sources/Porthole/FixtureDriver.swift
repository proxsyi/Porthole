import AppKit
import SwiftUI

@MainActor final class FixtureModel: ObservableObject {
    @Published var count = 0
    @Published var note = ""
    @Published var focused = false
    @Published var row = 1
    @Published var frames: [String: CGRect] = [:]
    func increment() { count += 1 }
}

private struct FixtureFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private extension View {
    func fixtureFrame(_ name: String) -> some View {
        background(GeometryReader { geometry in
            Color.clear.preference(key: FixtureFrames.self,
                value: [name: geometry.frame(in: .named("fixture"))])
        })
    }
}

struct FixtureView: View {
    @ObservedObject var model: FixtureModel
    @FocusState private var noteFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Porthole fixture").font(.title.bold())
                    Text("Native SwiftUI · synthetic data only").foregroundStyle(.secondary)
                }
                Spacer()
                Label("Local", systemImage: "lock.shield").font(.subheadline.weight(.medium))
                    .padding(8).background(.quaternary, in: Capsule())
            }
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Counter").font(.headline)
                    Text("\(model.count)").font(.system(size: 36, weight: .semibold, design: .monospaced))
                }
                Spacer()
                Button("Increment", systemImage: "plus") { model.increment() }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .fixtureFrame("button")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Practice text").font(.headline)
                TextField("Type a sample phrase", text: $model.note)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .focused($noteFocused).fixtureFrame("text")
                    .overlay(alignment: .trailing) {
                        if model.focused { Image(systemName: "cursorarrow.rays").foregroundStyle(.secondary).padding(.trailing, 7) }
                    }
            }
            Divider()
            Text("Scrollable items").font(.headline)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(1...20, id: \.self) { item in
                            HStack { Text("Fixture item \(item)"); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                                .padding(6).id(item)
                        }
                    }
                }
                .frame(maxHeight: 126)
                .fixtureFrame("scroll")
                .onChange(of: model.row) { _, item in scroll.scrollTo(item, anchor: .top) }
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .coordinateSpace(name: "fixture")
        .onPreferenceChange(FixtureFrames.self) { frames in
            Task { @MainActor in if model.frames != frames { model.frames = frames } }
        }
    }
}

/// The fixture is our own native window. It renders through AppKit and routes only
/// its known local SwiftUI controls using the measured, actual view geometry.
/// No system capture or input permissions are necessary for this driver.
@MainActor final class FixtureDriver {
    let model = FixtureModel()
    private let window: NSWindow
    private let host: NSHostingView<FixtureView>
    private let requiresVisibleWindow: Bool
    private(set) var running = true

    init(visible: Bool) {
        requiresVisibleWindow = visible
        let size = NSSize(width: 640, height: 460)
        host = NSHostingView(rootView: FixtureView(model: model))
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Porthole · Safe SwiftUI fixture"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 440, height: 420)
        window.contentMaxSize = NSSize(width: 1080, height: 750)
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        if visible { window.center(); window.orderFront(nil) }
    }
    func stop() { running = false; window.orderOut(nil) }

    func frame() -> BridgeFrame? {
        guard running, !requiresVisibleWindow || window.isVisible else { return nil }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let size = host.bounds.size
        guard size.width > 0, size.height > 0, size.width <= 1080, size.height <= 750,
              let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.72]),
              jpeg.count <= 2_000_000 else { return nil }
        let roles = ["button": "button", "text": "text field", "scroll": "scroll area"]
        let elements: [BridgeElement] = model.frames.compactMap { name, rect in
            guard let role = roles[name], rect.minX >= 0, rect.minY >= 0,
                  rect.maxX <= size.width, rect.maxY <= size.height else { return nil }
            return BridgeElement(role: role, x: rect.minX/size.width, y: rect.minY/size.height,
                width: rect.width/size.width, height: rect.height/size.height)
        }
        return BridgeFrame(jpeg: jpeg, width: Int(size.width), height: Int(size.height), elements: elements)
    }

    func perform(_ action: BridgeAction) async throws {
        guard running, !requiresVisibleWindow || window.isVisible else { throw ToolError("Fixture stopped or closed.") }
        let size = host.bounds.size
        switch action {
        case .click(let x, let y):
            let point = CGPoint(x: x*size.width, y: y*size.height)
            if model.frames["button"]?.contains(point) == true {
                model.focused = false; model.increment()
            } else if model.frames["text"]?.contains(point) == true {
                model.focused = true
            } else { model.focused = false }
        case .text(let text):
            guard model.focused, model.note.count + text.count <= 200,
                  text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                throw ToolError("Select the fixture's practice field first.")
            }
            model.note += text
        case .key(let key):
            switch key {
            case "Backspace" where model.focused: if !model.note.isEmpty { model.note.removeLast() }
            case "Escape", "Tab", "Enter": model.focused = false
            default: throw ToolError("That fixture key is not supported.")
            }
        case .scroll(let x, let y, _, let dy):
            let point = CGPoint(x: x*size.width, y: y*size.height)
            guard model.frames["scroll"]?.contains(point) == true else { return }
            model.row = min(20, max(1, model.row + (dy > 0 ? 1 : -1)))
        case .resize(let width, let height):
            guard (440...1080).contains(width), (420...750).contains(height) else {
                throw ToolError("Fixture dimensions must be 440–1080 × 420–750.")
            }
            window.setContentSize(NSSize(width: width, height: height))
            host.layoutSubtreeIfNeeded()
        }
    }
}

struct ToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
