import SwiftUI

struct SaveBar: View {
    let hasChanges: Bool
    let onSave: () -> Void
    let onDiscard: () -> Void
    var canSave = true

    @State private var confirmsDiscard = false

    var body: some View {
        if hasChanges {
            HStack {
                Image(systemName: "pencil.circle.fill")
                    .foregroundStyle(.orange)
                Text("Unsaved Changes")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                Spacer()

                Button("Discard", role: .destructive) {
                    confirmsDiscard = true
                }
                .keyboardShortcut(.escape, modifiers: [])

                Button("Save") {
                    onSave()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!canSave)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
            .glassEffect(.regular, in: .rect(cornerRadius: 0))
            .alert("Discard unsaved changes?", isPresented: $confirmsDiscard) {
                Button("Cancel", role: .cancel) {}
                Button("Discard Changes", role: .destructive, action: onDiscard)
            } message: {
                Text("Your edits since the last save will be lost.")
            }
        }
    }
}
