import AppKit
import ArchiveCore
import SwiftUI

@main
struct ArchiveApp: App {
    @StateObject private var model = AppModel()

    init() {
        // Lets the window come to the front when started with `swift run`.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("iMessage Archive") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 820, minHeight: 600)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.close()
                }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            header.padding()
            Divider()
            TabView {
                ArchiveTab().tabItem { Text("Archive") }
                SearchTab().tabItem { Text("Search") }
                ThreadsTab().tabItem { Text("Free iCloud space") }
            }
            .padding()
            .disabled(!model.isOpen)
            Divider()
            LogView().frame(height: 150)
        }
        .sheet(item: $model.plan) { plan in DeleteSheet(plan: plan) }
    }

    private var header: some View {
        HStack {
            TextField("Archive image on the external drive", text: $model.archivePath)
                .disabled(model.isOpen)
            Button("Choose…") { model.chooseArchive() }.disabled(model.isOpen)
            if model.isOpen {
                Button("Lock") { model.close() }.disabled(model.busy)
            } else {
                SecureField("Passphrase", text: $model.passphrase).frame(width: 160)
                Button("Unlock") { model.open() }.disabled(model.busy)
                Button("Create new…") { model.createArchive() }.disabled(model.busy)
            }
            if model.busy { ProgressView().controlSize(.small) }
        }
    }
}

struct LogView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.log.enumerated()), id: \.offset) { item in
                        Text(item.element)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(item.offset)
                    }
                }
                .padding(8)
            }
            .onChange(of: model.log.count) { count in
                proxy.scrollTo(count - 1, anchor: .bottom)
            }
        }
    }
}

struct ArchiveTab: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Before the first run, set Messages attachments to Download All and let the sync finish. "
                + "This app needs Full Disk Access to read your messages.")
                .foregroundStyle(.secondary)
            HStack {
                Button("Archive now") { model.runArchive() }.keyboardShortcut(.defaultAction)
                Button("Verify") { model.verify(deep: false) }
                Button("Verify thoroughly") { model.verify(deep: true) }
                Button("Browse conversations") { model.openInBrowser() }
            }
            .disabled(model.busy)
            Text("Each run adds what is new. Nothing is ever removed from the archive, "
                + "even after you delete it from Messages.")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SearchTab: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack {
            HStack {
                TextField("Words to find", text: $model.searchText).onSubmit { model.search() }
                TextField("Person (optional)", text: $model.searchWho).frame(width: 180).onSubmit { model.search() }
                Button("Search") { model.search() }.disabled(model.busy)
            }
            List(model.hits) { hit in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(hit.chatTitle).bold()
                        Text("\(hit.sender) · \(hit.when)").foregroundStyle(.secondary)
                        Spacer()
                        Button("Open") { model.openInBrowser(hit.chatGuid) }.buttonStyle(.link)
                    }
                    Text(hit.text).lineLimit(4).textSelection(.enabled)
                }
            }
        }
    }
}

struct ThreadsTab: View {
    @EnvironmentObject var model: AppModel
    private var marked: Int { model.threads.filter { $0.action == "delete" }.count }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Picker("Sort", selection: $model.sortOrder) {
                    ForEach(SortOrder.allCases) { Text($0.rawValue).tag($0) }
                }
                .frame(width: 240)
                Spacer()
                Text("Select one or many, then:").foregroundStyle(.secondary)
                Button("Mark delete") { model.mark("delete") }
                Button("Mark keep") { model.mark("keep") }
                Button("Clear mark") { model.mark(nil) }
            }
            .disabled(model.busy)
            Table(model.threads, selection: $model.selection) {
                TableColumn("Mark") { t in
                    Text(t.action ?? "").foregroundStyle(t.action == "delete" ? Color.red : Color.green)
                }
                .width(60)
                TableColumn("Conversation") { t in Text(t.title) }
                TableColumn("Messages") { t in Text("\(t.messages)") }.width(80)
                TableColumn("Attachments") { t in Text(t.megabytes) }.width(100)
                TableColumn("Last activity") { t in Text(t.lastDate) }.width(100)
            }
            HStack {
                Text("\(marked) marked for deletion. Only threads that pass a fresh verification are deleted.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Delete marked from Messages…") { model.prepareDelete() }
                    .disabled(model.busy || marked == 0)
            }
        }
    }
}

struct DeleteSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let plan: DeletePlan
    private var jobs: [DeleteJob] { model.deleteOnlyFirst ? Array(plan.jobs.prefix(1)) : plan.jobs }
    private var phrase: String { "DELETE \(jobs.count)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Delete from Messages and iCloud").font(.headline)
            Text("These threads will be removed from Messages on every device. They stay in the archive. "
                + "Do not use the Mac while this runs.")
            List {
                Section("Will be deleted") {
                    ForEach(jobs) { job in Text("\(job.title) (\(job.messages) messages)") }
                    if jobs.isEmpty { Text("Nothing is safe to delete yet.").foregroundStyle(.secondary) }
                }
                if !plan.skipped.isEmpty {
                    Section("Skipped") {
                        ForEach(plan.skipped) { s in
                            Text("\(s.thread.title): \(s.reason)").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(minHeight: 220)
            Toggle("Delete only the first thread, so I can check the result", isOn: $model.deleteOnlyFirst)
            HStack {
                TextField("Type \(phrase) to confirm", text: $model.deleteConfirmation).frame(width: 240)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Delete") {
                    let chosen = jobs
                    dismiss()
                    model.delete(chosen)
                }
                .disabled(jobs.isEmpty || model.deleteConfirmation != phrase)
            }
        }
        .padding()
        .frame(width: 560)
    }
}
