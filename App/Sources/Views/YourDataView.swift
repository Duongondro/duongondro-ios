import SwiftUI
import UniformTypeIdentifiers
import DuongondroStore

/// Settings › Your data: a full export, backup import, and a full purge, all self-service
/// (GDPR Articles 15, 17 and 20; design#40). Nobody has to email a human.
struct YourDataView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: AccountModel
    @StateObject private var exports = ExportController()
    @State private var pickingImport = false
    @State private var importing = false
    @State private var pendingImport: DataImport.Preview?
    @State private var importResult: ImportResult?
    @State private var importError: String?

    var body: some View {
        let busy = exports.working || importing
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                // As CodeShare's Manage my data: a card with one row per format, what
                // the export holds in the footer.
                CardSection(verbatimHeader: Self.exportHeader) {
                    ExportRows(controller: exports)
                }
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    Text("Every practice, session and streak, and everything the server keeps about your account. Your counts are decrypted on this phone and are readable in the file; the server never sees them. PDF to read and print, JSON for everything machine-readable, CSV as a ZIP with one table per kind of data.",
                         tableName: "Export")
                        .foregroundStyle(Theme.muted)
                    if exports.serverMissing {
                        Text("Your account data could not be fetched from the server, so the export holds only what is on this phone.",
                             tableName: "Export")
                            .foregroundStyle(Theme.destructive)
                    }
                }
                .font(.footnote)
                .padding(.horizontal, Theme.Space.l)
                .padding(.top, -Theme.Space.s)
                .fixedSize(horizontal: false, vertical: true)
                CardSection(header: "Import",
                            footer: "Restore practices and sessions from a Duongöndro JSON or CSV backup (.zip). Existing data is kept. PDF exports are for reading and printing only.") {
                    Button { pickingImport = true } label: {
                        Text("Import from backup")
                            .foregroundStyle(busy ? Theme.muted : Theme.accent)
                            .padding(.vertical, Theme.Space.s)
                            .frame(maxWidth: .infinity, minHeight: Theme.Size.minTap, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .disabled(busy)
                }
                // With an account, the server and the person's other phones lose it too.
                CardSection(footer: account.status == .none
                            ? LocalizedStringKey("Removes all your data from this phone. It cannot be undone.")
                            : LocalizedStringKey("Deletes your account and its data on the server, and everything on this phone. Your other phones are signed out but keep their copy. It cannot be undone.")) {
                    NavigationLink { DeleteEverythingView() } label: {
                        HStack {
                            Label("Delete everything", systemImage: "trash").foregroundStyle(Theme.destructive)
                            Spacer(minLength: Theme.Space.s)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.bold))
                                .foregroundStyle(Theme.muted)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, Theme.Space.s)
                        .frame(minHeight: Theme.Size.minTap)
                        .contentShape(Rectangle())
                    }
                }
            }
            .padding(.horizontal, Theme.Space.xl)
            .padding(.top, Theme.Space.l)
        }
        .buttonStyle(.plain)
        .background(Theme.ground.ignoresSafeArea())
        .navigationTitle("Your data")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(busy)
        .overlay { if busy { ProgressView() } }
        .fileImporter(isPresented: $pickingImport, allowedContentTypes: [.zip, .json]) { result in
            switch result {
            case .failure(let error):
                importError = error.localizedDescription
            case .success(let url):
                importing = true
                Task {
                    defer { importing = false }
                    do {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                        let data = try Data(contentsOf: url)
                        let parsed = try DataImport.parse(data)
                        let snapshot = try model.database.snapshot()
                        let known = try model.database.allSessionIDs()
                        pendingImport = DataImport.preview(parsed, against: snapshot, knownSessionIDs: known)
                    } catch {
                        importError = error.localizedDescription
                    }
                }
            }
        }
        .alert("Import backup?", isPresented: Binding(get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } })) {
            if let preview = pendingImport, preview.hasNewData {
                Button("Import") {
                    pendingImport = nil
                    importing = true
                    Task {
                        defer { importing = false }
                        do {
                            model.finalisePending()
                            importResult = try model.database.importBackup(preview.data)
                            await account.syncNow()
                        } catch {
                            importError = error.localizedDescription
                        }
                    }
                }
                Button("Cancel", role: .cancel) { pendingImport = nil }
            } else {
                Button("OK", role: .cancel) { pendingImport = nil }
            }
        } message: {
            if let preview = pendingImport {
                if preview.hasNewData {
                    Text("Add \(preview.newPractices) new practices and \(preview.newSessions) new sessions from this backup? Existing sessions are kept.")
                } else {
                    Text("Everything in this backup is already on this phone.")
                }
            }
        }
        .alert("Backup imported", isPresented: Binding(get: { importResult != nil }, set: { if !$0 { importResult = nil } })) {
            Button("OK", role: .cancel) { importResult = nil }
        } message: {
            if let r = importResult {
                Text("Added \(r.practicesAdded) practices and \(r.sessionsAdded) sessions.")
            }
        }
        .alert("Import failed", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK", role: .cancel) { importError = nil }
        } message: {
            Text(verbatim: importError ?? "")
        }
        .exportFailureAlert(exports)
    }

    static var exportHeader: String {
        String(localized: "Export", table: "Export", bundle: .appLanguage, locale: .appLanguage)
    }
}

extension View {
    func exportFailureAlert(_ exports: ExportController) -> some View {
        alert(Text("Export failed", tableName: "Export"),
              isPresented: Binding(get: { exports.problem != nil }, set: { if !$0 { exports.problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: exports.problem ?? "")
        }
    }
}

/// Typed confirmation, then the purge, then Welcome.
private struct DeleteEverythingView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: AccountModel
    @State private var typed = ""
    @State private var failure: String?
    @State private var running = false
    /// Set once the server confirmed: a retry after a failed local wipe skips it
    /// (the session is gone with the account, so a second delete would fail).
    @State private var serverDeleted = false
    @StateObject private var exports = ExportController()
    @State private var choosingFormat = false
    private let word = String(localized: "delete", bundle: .appLanguage, locale: .appLanguage, comment: "The word typed to confirm deleting everything; lowercase")

    var body: some View {
        let confirmed = typed.trimmingCharacters(in: .whitespaces).lowercased() == word.lowercased()
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                CardSection {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        Text(account.status == .none
                             ? LocalizedStringKey("This deletes every practice, session and streak on this phone, your reminders and any keys the app holds, then returns to the start.")
                             : LocalizedStringKey("This deletes your account and everything stored with it on the server: your encrypted sessions, friends, public streaks, friendship codes, passkeys and sign-ins. Your other phones are signed out and keep their own copy until you delete it there. On this phone it deletes every practice, session and streak, your reminders and the app's keys, then returns to the start."))
                            .foregroundStyle(Theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Export first if you want a copy.")
                            .foregroundStyle(Theme.muted)
                    }
                    .padding(.vertical, Theme.Space.m)
                    // As CodeShare's delete confirmation: export first, in any format.
                    Button { choosingFormat = true } label: {
                        Text("Export my data first", tableName: "Export")
                            .foregroundStyle(Theme.accent)
                            .padding(.vertical, Theme.Space.s)
                            .frame(maxWidth: .infinity, minHeight: Theme.Size.minTap, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                CardSection(header: "Type \u{201C}\(word)\u{201D} to confirm") {
                    TextField(word, text: $typed)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(minHeight: Theme.Size.minTap)
                }
                Button("Delete everything") {
                    running = true
                    Task {
                        defer { running = false }
                        do {
                            if !serverDeleted {
                                try await account.deleteOnServer()
                                serverDeleted = true
                            }
                            try Purge.run(model)
                            account.forget()
                        } catch {
                            failure = error.localizedDescription
                        }
                    }
                }
                .buttonStyle(FilledButtonStyle(fill: Theme.destructive, height: Theme.Size.button))
                .disabled(!confirmed || running)
                .opacity(confirmed ? 1 : 0.4)
            }
            .padding(.horizontal, Theme.Space.xl)
            .padding(.top, Theme.Space.l)
        }
        .background(Theme.ground.ignoresSafeArea())
        .navigationTitle("Delete everything")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(exports.working)
        .overlay { if exports.working { ProgressView() } }
        .confirmationDialog(Text("Export my data first", tableName: "Export"), isPresented: $choosingFormat, titleVisibility: .hidden) {
            ForEach(ExportFormat.allCases) { format in
                Button(format.rowTitle) { Task { await exports.export(format, model: model, account: account) } }
            }
            Button("Cancel", role: .cancel) {}
        }
        .exportFailureAlert(exports)
        .alert("Could not delete", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }
}
