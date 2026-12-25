import SwiftUI
import UIKit

struct SnoozePickerRequest: Identifiable {
    let id = UUID()
    let returnAt: Date?
}

struct SnoozeTimePicker: View {
    let returnAt: Date?
    let save: (Date) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedDate: Date
    @State private var now = Date.now
    @State private var timeZone = TimeZone.current
    @State private var saving = false
    @State private var failed = false

    init(returnAt: Date?, save: @escaping (Date) async throws -> Void) {
        self.returnAt = returnAt
        self.save = save
        let now = Date.now
        selectedDate = returnAt.flatMap { $0 > now ? $0 : nil } ?? now.addingTimeInterval(3600)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Return to Inbox") {
                    DatePicker("Return Date and Time", selection: $selectedDate, in: now...,
                               displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                        .accessibilityIdentifier("snooze-date-picker")
                    Button("In One Hour") { selectedDate = Date.now.addingTimeInterval(3600) }
                        .accessibilityIdentifier("snooze-one-hour")
                    Button("Tomorrow Morning") { selectTomorrowMorning() }
                        .accessibilityIdentifier("snooze-tomorrow-morning")
                }
            }
            .environment(\.timeZone, timeZone)
            .navigationTitle(returnAt == nil ? "Snooze" : "Change Snooze Time")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: submit)
                        .disabled(saving || selectedDate <= now)
                        .accessibilityIdentifier("snooze-save")
                }
            }
            .interactiveDismissDisabled(saving)
            .alert("Snooze Couldn't Be Saved", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            }
        }
        .task {
            while !Task.isCancelled {
                updateClock()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            updateClock()
        }
    }

    private func updateClock() {
        now = .now
        timeZone = .current
    }

    private func selectTomorrowMorning() {
        let calendar = Calendar.autoupdatingCurrent
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date.now),
              let morning = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow) else { return }
        selectedDate = morning
    }

    private func submit() {
        updateClock()
        // The store and service use whole seconds. Require the persisted instant to be in the future.
        let date = Date(timeIntervalSince1970: floor(selectedDate.timeIntervalSince1970))
        guard date > now else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await save(date)
                dismiss()
            } catch {
                failed = true
            }
        }
    }
}
