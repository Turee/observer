import AppKit
import ObserverCore
import SwiftUI

/// The "Save Image" window: a preview of the clipboard's image, an optional
/// title and note, Save and Cancel. It is a window of its own, opened from the
/// panel's "Save Image…", so it stays when the panel closes.
public struct ImageCaptureView: View {
    /// The window's scene id.
    public static let windowID = "save-image"

    @Bindable var model: ImageCaptureModel
    @Environment(\.dismissWindow) private var dismissWindow

    /// The dialog for `model`.
    public init(model: ImageCaptureModel) { self.model = model }

    static let notePlaceholder =
        "Optional context for reading the image, for example what the screenshot shows, who is in the thread or what to pay attention to."

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Image as Thread").font(.title3.weight(.semibold))
            preview
            VStack(alignment: .leading, spacing: 6) {
                Text("Title").font(.callout.weight(.medium))
                TextField("Thread title (optional)", text: $model.title)
                    .textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Note").font(.callout.weight(.medium))
                NoteEditor(text: $model.note, placeholder: Self.notePlaceholder)
                    .frame(height: 84)
            }
            Hint(symbol: "text.viewfinder", text: model.readingHint)
            if let error = model.error {
                Hint(symbol: "exclamationmark.circle", text: error, color: .red)
            }
            HStack {
                Spacer()
                Button("Cancel") {
                    model.discard()
                    dismissWindow(id: Self.windowID)
                }
                .keyboardShortcut(.cancelAction)
                if model.isSaving { ProgressView().controlSize(.small) }
                Button("Save") {
                    Task { if await model.save() { dismissWindow(id: Self.windowID) } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canSave)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onDisappear { model.discard() }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08))
                if let image = model.preview {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .padding(10)
                } else if model.error == nil {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading the clipboard…").font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Image(systemName: "photo.badge.exclamationmark").font(.largeTitle).foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 240)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
            if let size = model.sizeText {
                Text(size).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// A multi-line text field with a placeholder.
struct NoteEditor: View {
    @Binding var text: String
    let placeholder: String

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
            if text.isEmpty {
                Text(placeholder)
                    .font(.body)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .fixedSize(horizontal: false, vertical: true)
                    .allowsHitTesting(false)
            }
        }
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
    }
}
