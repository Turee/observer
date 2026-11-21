import SwiftUI

/// The content of a session window scene: builds the model for the window's reference.
public struct SessionWindowHost: View {
    let app: AppModel
    let ref: SessionRef?
    @State private var model: SessionDetailModel?

    public init(app: AppModel, ref: SessionRef?) {
        self.app = app
        self.ref = ref
    }

    public var body: some View {
        Group {
            if let model, app.deleted.contains(model.session) {
                Placeholder(symbol: "trash", text: "This session was deleted. Its folder is in the Trash.")
                    .frame(minWidth: 400, minHeight: 300)
            } else if let model {
                SessionWindow(model: model, app: app).navigationTitle(model.title)
            } else {
                Placeholder(symbol: "questionmark.folder", text: "This session could not be found.")
                    .frame(minWidth: 400, minHeight: 300)
            }
        }
        .onAppear {
            if model == nil, let ref { model = SessionDetailModel(app: app, ref: ref) }
        }
    }
}

/// The menu bar item: the state symbol, plus the elapsed time while recording.
/// A question mark bubble means a meeting's review asks something.
public struct MenuBarLabel: View {
    let app: AppModel

    public init(app: AppModel) { self.app = app }

    public var body: some View {
        let state = app.menuBarState
        HStack(spacing: 4) {
            StateImage(state: state)
            if app.recording.isRecording {
                Text(Formatting.clock(app.recording.elapsed)).monospacedDigit()
            }
        }
        .accessibilityLabel(state == .input ? "Observer: needs your answers" : "Observer: \(state.rawValue)")
    }
}
