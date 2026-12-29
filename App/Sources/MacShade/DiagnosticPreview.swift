import SwiftUI
import AppKit

/// The preview always uses the same immutable snapshot as the mailto link.
struct DiagnosticPreview: View {
    let entry: RecordedLaunch
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var failed = false
    @State private var copied = false

    private var recipient: String {
        Bundle.main.object(forInfoDictionaryKey: "MacShadeSupportEmail") as? String ?? ""
    }

    var body: some View {
        let report = entry.report
        let valid = DiagnosticReport.validRecipient(recipient)
        let url = report.mailto(recipient: recipient, note: note)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Diagnostic report", systemImage: "doc.text.magnifyingglass")
                    .font(.title2.bold())
                Spacer()
                Text(entry.date.formatted(date: .numeric, time: .shortened))
                    .foregroundStyle(Theme.muted)
            }
            Text("Only the text shown here goes into the draft. You send it yourself in your email app.")
                .font(.callout).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                if valid {
                    Label { Text(verbatim: recipient).textSelection(.enabled) }
                        icon: { Image(systemName: "envelope").foregroundStyle(Theme.accent) }
                }
                Text(verbatim: report.subject).font(.headline).textSelection(.enabled)
                Divider()
                TextField("What happened? (optional)", text: $note, axis: .vertical)
                    .lineLimit(2...4).textFieldStyle(.roundedBorder)
                    .onChange(of: note) { _ in copied = false; failed = false }
                ScrollView {
                    Text(verbatim: report.body).font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 200)
            }.padding(16).background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
            Group {
                if !valid { Text("No email address is set for this build. You can copy the report.") }
                else if url == nil { Text("The draft is too long. Shorten your note or copy the report.") }
                else if failed { Text("Could not open your email app. Copy the report instead.") }
                else { Text("Local logs may contain private information. They are not attached.").foregroundStyle(Theme.muted) }
            }.font(.callout).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(copied ? L("Report copied") : L("Copy report")) {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(report.message(note: note), forType: .string)
                }
                Button("Open email draft") {
                    guard let url else { return }
                    failed = !NSWorkspace.shared.open(url)
                }.buttonStyle(.borderedProminent).tint(Theme.accent).disabled(url == nil)
            }
        }
        .padding(22).frame(width: 570).background(Theme.rail).preferredColorScheme(.dark)
    }
}
