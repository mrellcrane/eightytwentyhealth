import SwiftUI
import UIKit
import SwiftData
import AuthenticationServices
import UniformTypeIdentifiers
import EightyTwentyCore

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.modelContext) private var context
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    @AppStorage(PrefKey.usesMiles) private var usesMiles = Units.defaultUsesMiles
    @AppStorage(PrefKey.moodReminderOn) private var moodReminderOn = false
    @AppStorage(PrefKey.moodReminderMinutes) private var moodReminderMinutes = 13 * 60
    @AppStorage(PrefKey.gratitudeReminderOn) private var gratitudeReminderOn = false
    @AppStorage(PrefKey.gratitudeReminderMinutes) private var gratitudeReminderMinutes = 21 * 60
    @AppStorage(PrefKey.windDownOn) private var windDownOn = true
    @AppStorage(PrefKey.bedtimeMinutes) private var bedtimeMinutes = 22 * 60 + 15
    @AppStorage(PrefKey.windDownLeadMinutes) private var windDownLeadMinutes = 45
    @AppStorage(PrefKey.morningBriefOn) private var morningBriefOn = true
    @AppStorage(PrefKey.workStartMinutes) private var workStartMinutes = 6 * 60
    @AppStorage(PrefKey.workEndMinutes) private var workEndMinutes = 16 * 60
    @AppStorage(PrefKey.workWeekdaysOnly) private var workWeekdaysOnly = true

    @AppStorage(PrefKey.coachNotes) private var coachNotes = ""
    @AppStorage(PrefKey.weightKilograms) private var weightKilograms = 0.0
    @State private var connecting = false
    @State private var latestBackupURL: URL?
    @State private var importing = false
    @State private var message: String?
    @State private var copiedLink = false
    @State private var confirmingNewLink = false

    var body: some View {
        Form {
            ouraSection
            healthSection
            connectorSection
            ClaudeKeySection()
            ElevenLabsSection()
            coachSection
            backupSection
            sleepAndMorningSection
            workSection
            remindersSection

            Section {
                Picker("Distance", selection: $usesMiles) {
                    Text("Miles").tag(true)
                    Text("Kilometers").tag(false)
                }
                .pickerStyle(.segmented)
                LabeledContent("Weight") {
                    HStack(spacing: 4) {
                        TextField("Not set", text: weightText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                        Text(usesMiles ? "lb" : "kg").foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Units")
            } footer: {
                Text("Your weight gives the runs and walks you record their calories in Apple Health. A new weigh-in in Apple Health updates it.")
            }

            barsSection
        }
        .navigationTitle("Settings")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            restore(result)
        }
        .alert("Backup", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    /// Weight in whole pounds or kilograms, as you've picked for distance; stored in kg.
    private var weightText: Binding<String> {
        let perUnit = usesMiles ? Units.kilogramsPerPound : 1
        return Binding(
            get: { weightKilograms > 0 ? String(Int((weightKilograms / perUnit).rounded())) : "" },
            set: { weightKilograms = (Double($0) ?? 0) * perUnit }
        )
    }

    // MARK: Oura

    private var ouraSection: some View {
        Section {
            if !model.oura.isConfigured {
                Text("Add your Oura client ID and secret to Config/Secrets.xcconfig, then rebuild. See the README.")
                    .foregroundStyle(.secondary)
            } else if model.oura.isConnected {
                Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Button {
                    Task { await model.sync.sync(context: context) }
                } label: {
                    HStack {
                        Text("Sync now")
                        Spacer()
                        if model.sync.isSyncing { ProgressView() }
                    }
                }
                .disabled(model.sync.isSyncing)
                Button("Disconnect", role: .destructive) {
                    Task { await model.oura.disconnect() }
                }
            } else {
                Button {
                    connecting = true
                    Task {
                        do {
                            try await model.oura.connect(using: webAuthenticationSession)
                            await model.sync.sync(context: context)
                        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                            // You closed the sheet; nothing to report.
                        } catch {
                            model.notice = "Couldn't connect Oura: \(error.localizedDescription)"
                        }
                        connecting = false
                    }
                } label: {
                    HStack {
                        Text("Connect Oura")
                        Spacer()
                        if connecting { ProgressView() }
                    }
                }
                .disabled(connecting)
            }
            if let last = model.sync.lastSyncedAt {
                LabeledContent("Last sync") { Text(last, style: .relative) + Text(" ago") }
            }
            if let error = model.sync.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Oura")
        } footer: {
            Text("Readiness, sleep, HRV, stress and your Oura tags and Moments. Tags like alcohol or late caffeine become activity logs automatically.")
        }
    }

    // MARK: Apple Health

    private var healthSection: some View {
        Section {
            if model.healthAsked == true {
                Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Link("Change access in the Health app", destination: URL(string: "x-apple-health://")!)
            } else {
                Button("Allow Apple Health access") {
                    Task { await model.connectHealth() }
                }
                .disabled(!model.healthKit.isAvailable)
            }
        } header: {
            Text("Apple Health")
        } footer: {
            Text("Reads steps, workouts, exercise minutes, active calories, weight, VO2 max, mindful minutes and moods you log in the Health app. Writes your check-ins, meditations and runs, so Apple Health holds a second copy."
                + (model.healthAsked == true ? " To change what 80/20 can read or write: Health app > your profile picture > Apps > 80/20." : ""))
        }
        .task { await model.refreshHealthStatus() }
    }

    // MARK: Claude.ai connector

    private var connectorSection: some View {
        let server = model.healthServer
        return Section {
            if !server.isConfigured {
                Text("Not set up yet").foregroundStyle(.secondary)
            } else {
                if let url = server.connectorURL {
                    Button(copiedLink ? "Copied" : "Copy the link for claude.ai") {
                        UIPasteboard.general.string = url.absoluteString
                        copiedLink = true
                    }
                }
                LabeledContent("Last sent") {
                    if server.isUploading {
                        ProgressView()
                    } else {
                        Text(server.lastUploadAt.map { $0.formatted(.relative(presentation: .named)) } ?? "Not yet")
                    }
                }
                if let error = server.lastError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                Button("Send now") {
                    Task { await model.uploadHealth(force: true) }
                }
                .disabled(server.isUploading)
                if server.connectorURL != nil {
                    Button("Make a new link", role: .destructive) { confirmingNewLink = true }
                        .confirmationDialog("The old link stops working. Paste the new one into claude.ai.",
                                            isPresented: $confirmingNewLink, titleVisibility: .visible) {
                            Button("Make a new link", role: .destructive) {
                                copiedLink = false
                                Task { await model.replaceConnectorLink() }
                            }
                        }
                }
            }
        } header: {
            Text("Claude.ai connector")
        } footer: {
            Text(server.isConfigured
                 ? "Lets Claude on claude.ai read your workouts, steps, exercise minutes, active calories, weight, and Oura sleep and readiness. Sent every time the app syncs. In claude.ai: Settings > Connectors > Add custom connector, then paste the link. Anyone with the link can read these numbers, so keep it to yourself."
                 : "Lets Claude on claude.ai read your Apple Health workouts, steps and weight. Needs the Cloudflare token in the GitHub repo's secrets; see server/README.md.")
        }
    }

    // MARK: Coach

    /// Notes for the chat. The API key lives in `ClaudeKeySection`, shared by both coaches.
    private var coachSection: some View {
        Section {
            TextEditor(text: $coachNotes)
                .frame(minHeight: 120)
        } header: {
            Text("Notes for the chat")
        } footer: {
            Text("Your history, injuries, goals, anything the chat (the sparkles on Today) should keep in mind. They stay on this iPhone and go to Claude with each chat.")
        }
    }

    // MARK: Backups

    private var backupSection: some View {
        Section {
            LabeledContent("iCloud") {
                Text(FileManager.default.ubiquityIdentityToken != nil ? "Signed in" : "Off")
                    .foregroundStyle(FileManager.default.ubiquityIdentityToken != nil ? Color.green : Color.red)
            }
            if let last = model.backup.lastBackupAt {
                LabeledContent("Last backup") { Text(last, style: .relative) + Text(" ago") }
                if !model.backup.lastLocations.isEmpty {
                    LabeledContent("Saved to", value: model.backup.lastLocations.joined(separator: " + "))
                }
            } else {
                Text("No backup yet. One runs automatically once you've logged something.")
                    .foregroundStyle(.secondary)
            }
            Button("Back up now") {
                Task { latestBackupURL = await model.backup.backupNow(context: context) }
            }
            if let latestBackupURL {
                ShareLink(item: latestBackupURL) {
                    Label("Share latest backup", systemImage: "square.and.arrow.up")
                }
            }
            Button("Restore from a backup file") { importing = true }
            if let error = model.backup.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Your data")
        } footer: {
            Text("Mood, gratitude and activity logs and coach conversations sync through iCloud. On top of that, a plain JSON backup is written daily to iCloud Drive and to Files > On My iPhone > 80/20. Restoring only adds missing entries; it never overwrites or deletes.")
        }
    }

    private func restore(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let counts = try model.backup.restore(from: url, context: context)
            message = counts.total == 0
                ? "Everything in that file is already here."
                : "Restored \(counts.moods) moods, \(counts.gratitude) gratitude entries, \(counts.activities) activities, \(counts.coach) coach conversations and \(counts.studies) studies."
        } catch {
            message = "Couldn't restore: \(error.localizedDescription)"
        }
    }

    // MARK: Wind-down and morning brief

    private var sleepAndMorningSection: some View {
        Section {
            Toggle("Wind-down reminder", isOn: $windDownOn)
            if windDownOn {
                DatePicker("Target bedtime", selection: minutesBinding($bedtimeMinutes), displayedComponents: .hourAndMinute)
                Picker("Remind me", selection: $windDownLeadMinutes) {
                    ForEach([15, 30, 45, 60, 90], id: \.self) { Text("\($0) min before").tag($0) }
                }
            }
            Toggle("Morning brief", isOn: $morningBriefOn)
        } header: {
            Text("Sleep and mornings")
        } footer: {
            Text("The morning brief arrives after Oura has your night: both bars, the number dragging them, and one thing to do. iOS decides exactly when background refresh runs and learns from when you use the app, so it can come later than you'd like, or not at all on a day you open the app first (you've seen it then). Opening the Oura app in the morning gets your night uploaded sooner.")
        }
        .onChange(of: windDownOn) { updateReminders() }
        .onChange(of: bedtimeMinutes) { updateReminders() }
        .onChange(of: windDownLeadMinutes) { updateReminders() }
    }

    // MARK: Work hours

    private var workSection: some View {
        Section {
            DatePicker("Start", selection: minutesBinding($workStartMinutes), displayedComponents: .hourAndMinute)
            DatePicker("End", selection: minutesBinding($workEndMinutes), displayedComponents: .hourAndMinute)
            Toggle("Weekdays only", isOn: $workWeekdaysOnly)
        } header: {
            Text("Work hours")
        } footer: {
            Text("The coach plans around these: during work it sticks to things you can do at a desk or on a short break.")
        }
    }

    // MARK: Reminders

    private var remindersSection: some View {
        Section("Reminders") {
            Toggle("Mood check-in", isOn: $moodReminderOn)
            if moodReminderOn {
                DatePicker("Time", selection: minutesBinding($moodReminderMinutes), displayedComponents: .hourAndMinute)
            }
            Toggle("Evening gratitude", isOn: $gratitudeReminderOn)
            if gratitudeReminderOn {
                DatePicker("Time", selection: minutesBinding($gratitudeReminderMinutes), displayedComponents: .hourAndMinute)
            }
        }
        .onChange(of: moodReminderOn) { updateReminders() }
        .onChange(of: moodReminderMinutes) { updateReminders() }
        .onChange(of: gratitudeReminderOn) { updateReminders() }
        .onChange(of: gratitudeReminderMinutes) { updateReminders() }
    }

    private func minutesBinding(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding(
            get: { Date.todayAt(minutes: minutes.wrappedValue) },
            set: { minutes.wrappedValue = $0.minutesSinceMidnight }
        )
    }

    private func updateReminders() {
        Task { await model.applyReminderSettings() }
    }

    // MARK: How the bars work

    private var barsSection: some View {
        Section {
            ForEach(BarKind.allCases) { kind in
                let weights = BarWeights.default.weights(for: kind).sorted { $0.value > $1.value }
                VStack(alignment: .leading, spacing: 4) {
                    Text(kind.title).font(.headline)
                    Text(weights.map { "\($0.key.title) \(Int(($0.value * 100).rounded()))%" }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("How the bars work")
        } footer: {
            Text("75 means your normal. Missing data is left out and the rest re-weighted, never counted as zero.")
        }
    }
}
