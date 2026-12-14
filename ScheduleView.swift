import SwiftUI
import UIKit

fileprivate struct ScheduleFreeWindow: Identifiable {
    let startMinute: Int
    let endMinute: Int

    var id: Int { startMinute }
}

// Личная заметка занимает в сетке ровно 30 минут
private let snNoteDurationMinutes = 30

private func minutes(from time: String) -> Int? {
    let parts = time.split(separator: ":")
    guard let hour = Int(parts.first ?? ""),
          let minute = Int(parts.count > 1 ? parts[1] : "0"),
          (0..<24).contains(hour),
          (0..<60).contains(minute) else { return nil }
    return hour * 60 + minute
}

private func timeString(fromMinutes totalMinutes: Int) -> String {
    let normalized = max(0, totalMinutes)
    return String(format: "%02d:%02d", normalized / 60, normalized % 60)
}

private func appointmentStartDate(_ appointment: Appointment) -> Date? {
    let dateParts = appointment.appointmentDate.split(separator: "-").compactMap { Int($0) }
    let timeParts = appointment.time.split(separator: ":").compactMap { Int($0) }
    guard dateParts.count == 3,
          let hour = timeParts.first else { return nil }
    let year = dateParts[0]
    let month = dateParts[1]
    let day = dateParts[2]
    let minute = timeParts.count > 1 ? timeParts[1] : 0

    var components = DateComponents()
    components.calendar = Calendar(identifier: .gregorian)
    components.timeZone = Calendar.current.timeZone
    components.year = year
    components.month = month
    components.day = day
    components.hour = hour
    components.minute = minute
    return Calendar.current.date(from: components)
}

private func appointmentEndTime(_ appointment: Appointment) -> String {
    let start = minutes(from: appointment.time) ?? 0
    return timeString(fromMinutes: start + max(appointment.duration ?? 60, 0))
}

private func appointmentIsPast(_ appointment: Appointment, at date: Date = Date()) -> Bool {
    if appointment.status == .completed || appointment.status == .noShow { return true }
    guard let start = appointmentStartDate(appointment) else { return false }
    return start.addingTimeInterval(TimeInterval(max(appointment.duration ?? 60, 0))) <= date
}

private func capitalizedFirst(_ value: String) -> String {
    guard let first = value.first else { return value }
    return String(first).uppercased() + value.dropFirst()
}

private func formattedRubles(_ value: Int) -> String {
    let prefix = value < 0 ? "−" : ""
    let digits = String(value.magnitude)
    var grouped = ""
    for (index, character) in digits.enumerated() {
        if index > 0 && (digits.count - index) % 3 == 0 {
            grouped.append(" ")
        }
        grouped.append(character)
    }
    return prefix + grouped + " ₽"
}

@MainActor
final class ScheduleViewModel: ObservableObject {
    @Published var selectedDate: Date = Calendar.current.startOfDay(for: Date())
    @Published var appointments: [Appointment] = []
    @Published var notes: [PersonalNote] = []
    @Published var dayCounts: [String: Int] = [:]
    @Published var blockedDays: Set<String> = []
    @Published var workStart = 9
    @Published var workEnd = 20
    @Published var bookingLink = ""
    @Published var isLoading = false
    @Published private(set) var scheduleError: String?
    @Published var selectedAppointment: Appointment? = nil
    @Published var showNewAppointment = false
    @Published var showNewNote = false
    @Published var preselectedTime: String? = nil
    @Published var waitlist: [WaitlistEntry] = []

    private let api = APIClient.shared
    private let calendar = Calendar.current
    private var activeScheduleRequestID: UUID?

    var dates: [Date] {
        (-180..<185).compactMap { offset -> Date? in
            guard let date = calendar.date(byAdding: .day, value: offset, to: Date()) else { return nil }
            return calendar.startOfDay(for: date)
        }
    }

    var selectedDateFormatted: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, d MMMM"
        formatter.locale = Locale(identifier: "ru_RU")
        return capitalizedFirst(formatter.string(from: selectedDate))
    }

    var relativeDayLabel: String {
        if calendar.isDateInToday(selectedDate) { return "Сегодня" }
        if calendar.isDateInTomorrow(selectedDate) { return "Завтра" }
        if calendar.isDateInYesterday(selectedDate) { return "Вчера" }
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE"
        formatter.locale = Locale(identifier: "ru_RU")
        return capitalizedFirst(formatter.string(from: selectedDate))
    }

    var isToday: Bool { calendar.isDateInToday(selectedDate) }

    var timelineStartHour: Int {
        let earliestAppointment = appointments.compactMap { minutes(from: $0.time) }.min() ?? workStart * 60
        return max(0, min(23, min(workStart, earliestAppointment / 60)))
    }

    var timelineEndHour: Int {
        let latestEnd = appointments.compactMap { appointment -> Int? in
            guard let start = minutes(from: appointment.time) else { return nil }
            return start + max(appointment.duration ?? 60, 0)
        }.max() ?? workEnd * 60
        let requiredEnd = max(workEnd, Int(ceil(Double(latestEnd) / 60.0)))
        return max(timelineStartHour + 1, min(24, requiredEnd))
    }

    func isToday(_ date: Date) -> Bool {
        calendar.isDateInToday(date)
    }

    func isBlocked(_ date: Date) -> Bool {
        blockedDays.contains(dateString(date))
    }

    func dayCount(for date: Date) -> Int {
        dayCounts[dateString(date)] ?? 0
    }

    func dateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    func hourSlots() -> [Int] {
        let end = max(timelineStartHour + 1, timelineEndHour)
        return Array(timelineStartHour..<end)
    }

    func positionForAppointment(_ appointment: Appointment) -> CGFloat {
        positionForMinutes(minutes(from: appointment.time) ?? 0)
    }

    func positionForTime(_ time: String) -> CGFloat {
        positionForMinutes(minutes(from: time) ?? 0)
    }

    func positionForMinutes(_ totalMinutes: Int) -> CGFloat {
        CGFloat(totalMinutes - timelineStartHour * 60) / 60.0 * 64
    }

    func heightForAppointment(_ appointment: Appointment) -> CGFloat {
        CGFloat(max(appointment.duration ?? 60, 0)) / 60.0 * 64
    }

    fileprivate func heightForFreeWindow(_ window: ScheduleFreeWindow) -> CGFloat {
        min(max(CGFloat(window.endMinute - window.startMinute) / 60.0 * 64 - 4, 0), 56)
    }

    func containsTimelineTime(_ date: Date) -> Bool {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let currentMinutes = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        return currentMinutes >= timelineStartHour * 60 && currentMinutes <= timelineEndHour * 60
    }

    func nextAppointment(at date: Date) -> Appointment? {
        appointments
            .filter { $0.status == .confirmed || $0.status == .pending }
            .filter { !appointmentIsPast($0, at: date) }
            .sorted { $0.time < $1.time }
            .first
    }

    func countdownText(to appointment: Appointment, at date: Date) -> String {
        guard let targetMinutes = minutes(from: appointment.time) else { return "Следующая запись" }
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let currentMinutes = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        let remaining = max(targetMinutes - currentMinutes, 0)
        if remaining < 60 { return "Следующая через \(remaining) мин" }
        let hours = remaining / 60
        let minutes = remaining % 60
        return minutes == 0
            ? "Следующая через \(hours) ч"
            : "Следующая через \(hours) ч \(minutes) мин"
    }

    func freeMinutes(at date: Date) -> Int {
        let bounds = availabilityBounds(at: date)
        let busyMinutes = mergedBusyIntervals(from: bounds.start, to: bounds.end)
            .reduce(0) { $0 + ($1.end - $1.start) }
        return max(bounds.end - bounds.start - busyMinutes, 0)
    }

    fileprivate func freeWindows(at date: Date) -> [ScheduleFreeWindow] {
        let bounds = availabilityBounds(at: date)
        guard bounds.end > bounds.start else { return [] }
        let intervals = mergedBusyIntervals(from: bounds.start, to: bounds.end)
        var windows: [ScheduleFreeWindow] = []
        var cursor = bounds.start

        for interval in intervals {
            if interval.start - cursor >= 60 {
                windows.append(ScheduleFreeWindow(startMinute: cursor, endMinute: interval.start))
            }
            cursor = max(cursor, interval.end)
        }

        if bounds.end - cursor >= 60 {
            windows.append(ScheduleFreeWindow(startMinute: cursor, endMinute: bounds.end))
        }
        return windows
    }

    func hoursLabel(minutes totalMinutes: Int) -> String {
        let hours = Double(totalMinutes) / 60.0
        if hours.rounded() == hours { return String(Int(hours)) }
        return String(format: "%.1f", hours)
            .replacingOccurrences(of: ".", with: ",")
    }

    func selectSlot(hour: Int) {
        preselectedTime = String(format: "%02d:00", hour)
        showNewAppointment = true
    }

    func loadInitialData() async {
        async let configuration: Void = loadConfiguration()
        async let schedule: Void = loadSchedule()
        _ = await (configuration, schedule)
        await loadDayCountsIfNeeded()
    }

    func loadSelectedDayData() async {
        await loadSchedule()
        guard !Task.isCancelled else { return }
        await loadDayCountsIfNeeded()
    }

    func loadSchedule() async {
        let requestedDate = dateString(selectedDate)
        let requestID = UUID()
        activeScheduleRequestID = requestID
        isLoading = true

        async let appointmentResponse = api.request(.schedule(date: requestedDate), as: ScheduleResponse.self)
        async let notesResponse = api.request(.getNotes(date: requestedDate), as: PersonalNotesResponse.self)
        let loadedAppointments: [Appointment]
        let errorMessage: String?
        do {
            loadedAppointments = try await appointmentResponse.appointments
                .filter { $0.status != .cancelled }
                .sorted { $0.time < $1.time }
            errorMessage = nil
        } catch let error as URLError {
            loadedAppointments = []
            errorMessage = "Ошибка сети iOS: \(error.code.rawValue)."
        } catch {
            loadedAppointments = []
            errorMessage = error.localizedDescription
        }
        let loadedNotes = (try? await notesResponse)?.notes.sorted { $0.time < $1.time } ?? []

        guard activeScheduleRequestID == requestID,
              dateString(selectedDate) == requestedDate,
              !Task.isCancelled else { return }
        scheduleError = errorMessage
        appointments = loadedAppointments
        dayCounts[requestedDate] = loadedAppointments.count
        notes = loadedNotes
        isLoading = false
        // Лист ожидания на этот день: ошибка сети не должна мешать расписанию
        if let waitlistResponse: WaitlistResponse = try? await api.request(
            .waitlistEntries(dateFrom: requestedDate, dateTo: requestedDate),
            as: WaitlistResponse.self
        ) {
            waitlist = waitlistResponse.entries
        } else {
            waitlist = []
        }
        // Виджет «Сегодня» должен увидеть новую запись сразу
        Task { await SBWidgetSync.shared.refresh() }
    }

    /// Убрать клиентку из листа ожидания: сначала с сервера, потом из экрана
    func removeWaitlistEntry(_ entry: WaitlistEntry) async {
        guard let resp: MessageResponse = try? await api.request(
            .removeWaitlistEntry(id: entry.id),
            as: MessageResponse.self
        ), resp.ok else { return }
        waitlist.removeAll { $0.id == entry.id }
        HapticManager.success()
    }

    func deleteNote(_ note: PersonalNote) async {
        notes.removeAll { $0.id == note.id }
        let _ = try? await api.request(.deleteNote(id: note.id), as: MessageResponse.self)
    }

    func cancelAppointment(_ id: Int) async {
        appointments.removeAll { $0.id == id }
        let key = dateString(selectedDate)
        dayCounts[key] = max((dayCounts[key] ?? 0) - 1, 0)
        let _ = try? await api.request(.cancelAppointment(id: id), as: MessageResponse.self)
    }

    private func loadConfiguration() async {
        async let profile: Void = loadWorkHours()
        async let blocked: Void = loadBlockedDays()
        async let link: Void = loadBookingLink()
        _ = await (profile, blocked, link)
    }

    private func loadWorkHours() async {
        guard let profile = try? await api.request(.me, as: MasterProfile.self) else { return }
        guard profile.workStart >= 0,
              profile.workStart < 24,
              profile.workEnd > profile.workStart,
              profile.workEnd <= 24 else { return }
        workStart = profile.workStart
        workEnd = profile.workEnd
    }

    private func loadBlockedDays() async {
        guard let response = try? await api.request(.getBlockedDays, as: BlockedDaysResponse.self) else { return }
        blockedDays = Set(response.blockedDays)
    }

    private func loadBookingLink() async {
        guard let response = try? await api.request(.getBookingLink, as: BookingLinkResponse.self) else { return }
        let slug = response.bookingLink.trimmingCharacters(in: .whitespacesAndNewlines)
        bookingLink = slug.isEmpty ? "" : "\(APIConfig.host)/book/\(slug)"
    }

    private func loadDayCountsIfNeeded() async {
        let visibleDates = (-7...14).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: selectedDate)
        }
        let missingDates = visibleDates.filter { dayCounts[dateString($0)] == nil }
        guard !missingDates.isEmpty else { return }

        let loadedCounts = await withTaskGroup(
            of: (String, Int).self,
            returning: [String: Int].self
        ) { group in
            for date in missingDates {
                let key = dateString(date)
                group.addTask { [api] in
                    let response = try? await api.request(.schedule(date: key), as: ScheduleResponse.self)
                    let count = response?.appointments.filter { $0.status != .cancelled }.count ?? 0
                    return (key, count)
                }
            }

            var result: [String: Int] = [:]
            for await (key, count) in group {
                guard !Task.isCancelled else { return result }
                result[key] = count
            }
            return result
        }

        for (key, count) in loadedCounts where dayCounts[key] == nil {
            dayCounts[key] = count
        }
    }

    private func availabilityBounds(at date: Date) -> (start: Int, end: Int) {
        let start = workStart * 60
        let end = workEnd * 60
        guard isToday else { return (start, end) }
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let currentMinutes = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        return (max(start, min(currentMinutes, end)), end)
    }

    private func mergedBusyIntervals(from start: Int, to end: Int) -> [(start: Int, end: Int)] {
        let appointmentIntervals: [(start: Int, end: Int)] = appointments.compactMap { appointment in
            guard let appointmentStart = minutes(from: appointment.time) else { return nil }
            let intervalStart = max(start, appointmentStart)
            let intervalEnd = min(end, appointmentStart + max(appointment.duration ?? 60, 0))
            guard intervalEnd > intervalStart else { return nil }
            return (intervalStart, intervalEnd)
        }

        // Заметки тоже заняты: 30 минут от времени заметки
        let noteIntervals: [(start: Int, end: Int)] = notes.compactMap { note in
            guard let noteStart = minutes(from: note.time) else { return nil }
            let intervalStart = max(start, noteStart)
            let intervalEnd = min(end, noteStart + snNoteDurationMinutes)
            guard intervalEnd > intervalStart else { return nil }
            return (intervalStart, intervalEnd)
        }

        let intervals = (appointmentIntervals + noteIntervals)
            .sorted { $0.start < $1.start }

        var merged: [(start: Int, end: Int)] = []
        for interval in intervals {
            if let last = merged.last, interval.start <= last.end {
                merged[merged.count - 1].end = max(last.end, interval.end)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }
}

struct ScheduleView: View {
    @StateObject private var vm = ScheduleViewModel()
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var editingAppointment: Appointment? = nil
    @State private var showMonthPicker = false
    @State private var pickerMonth = Date()
    @State private var showFabMenu = false
    @State private var isFabPressed = false
    // Лист «Поделиться окнами»
    @State private var showShareWindows = false
    // Тап по половине часа: хранит выбранное время для диалога
    @State private var snTappedTime: String?
    // Заметка, ожидающая подтверждения удаления
    @State private var snNotePendingDeletion: PersonalNote?
    // Время, с которым открывается NewNoteView
    @State private var snNoteTime: String?
    // Лист ожидания на выбранный день
    @State private var showWaitlistSheet = false

    private let timelineHourHeight: CGFloat = 64
    private let timelineGutter: CGFloat = 58

    // Высота блока заметки — половина часа, но не меньше 30pt
    private var snNoteHeight: CGFloat {
        max(timelineHourHeight / 2, 30)
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            theme.backgroundDeep.ignoresSafeArea()

            VStack(spacing: 0) {
                headerSection
                dateStrip
                summaryCard
                waitlistBanner
                dayContent
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            fabButton
                .padding(.trailing, 20)
                .padding(.bottom, 120)
        }
        .sheet(isPresented: $vm.showNewAppointment) {
            NewAppointmentView(preselectedTime: vm.preselectedTime, selectedDate: vm.selectedDate)
                .environment(\.theme, theme)
        }
        .sheet(isPresented: $showWaitlistSheet) {
            WLDaySheet(
                entries: vm.waitlist,
                dayTitle: vm.selectedDateFormatted,
                theme: theme,
                onRemove: { entry in
                    Task { await vm.removeWaitlistEntry(entry) }
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(28)
        }
        .sheet(item: $vm.selectedAppointment) { appointment in
            AppointmentDetailSheet(
                appointment: appointment,
                theme: theme,
                onCancel: {
                    Task { await vm.cancelAppointment(appointment.id) }
                    vm.selectedAppointment = nil
                },
                onEdit: {
                    vm.selectedAppointment = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        editingAppointment = appointment
                    }
                },
                onStatusChange: { newStatus in
                    if let index = vm.appointments.firstIndex(where: { $0.id == appointment.id }) {
                        let old = vm.appointments[index]
                        vm.appointments[index] = Appointment(
                            id: old.id,
                            clientId: old.clientId,
                            masterId: old.masterId,
                            procedure: old.procedure,
                            appointmentDate: old.appointmentDate,
                            time: old.time,
                            price: old.price,
                            notes: old.notes,
                            status: newStatus,
                            depositStatus: old.depositStatus,
                            depositAmount: old.depositAmount,
                            clientName: old.clientName,
                            clientPhone: old.clientPhone,
                            serviceDoneAt: old.serviceDoneAt,
                            duration: old.duration
                        )
                    }
                    vm.selectedAppointment = nil
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(28)
        }
        .sheet(item: $editingAppointment) { appointment in
            EditAppointmentView(appointment: appointment, onUpdated: {
                editingAppointment = nil
                Task { await vm.loadSelectedDayData() }
            })
            .environment(\.theme, theme)
        }
        .confirmationDialog(
            snTappedTime ?? "Выберите время",
            isPresented: Binding(
                get: { snTappedTime != nil },
                set: { isPresented in
                    if !isPresented { snTappedTime = nil }
                }
            ),
            titleVisibility: .visible
        ) {
            Button("Записать клиента") { snStartAppointment() }
            Button("Личное дело") { snStartNote() }
            Button("Отмена", role: .cancel) { snTappedTime = nil }
        } message: {
            Text("Что запланировать на это время?")
        }
        .confirmationDialog(
            snNoteDeleteTitle,
            isPresented: Binding(
                get: { snNotePendingDeletion != nil },
                set: { isPresented in
                    if !isPresented { snNotePendingDeletion = nil }
                }
            ),
            titleVisibility: .visible
        ) {
            Button("Удалить заметку", role: .destructive) { snDeletePendingNote() }
            Button("Отмена", role: .cancel) { snNotePendingDeletion = nil }
        } message: {
            Text("Заметка исчезнет из расписания.")
        }
        .task {
            await vm.loadInitialData()
        }
        .onChange(of: vm.selectedDate) { _, _ in
            Task { await vm.loadSelectedDayData() }
        }
    }

    /// Кнопка «Поделиться окнами» рядом с колокольчиком
    private var shareWindowsButton: some View {
        Button {
            HapticManager.light()
            showShareWindows = true
        } label: {
            Image(systemName: "paperplane")
                .font(.system(size: 18))
                .foregroundColor(theme.textPrimary)
                .frame(width: 44, height: 44)
                .background(theme.backgroundCard, in: Circle())
                .overlay(
                    Circle().stroke(theme.borderSubtle, lineWidth: 1)
                )
                .contentShape(Circle())
        }
        .buttonStyle(CLPressStyle(scale: 0.9))
        .accessibilityLabel("Поделиться окнами")
    }

    // Лист ожидания: в этом дне кто-то ждёт свободного окна
    @ViewBuilder
    private var waitlistBanner: some View {
        if !vm.waitlist.isEmpty {
            Button {
                HapticManager.light()
                showWaitlistSheet = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "hourglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(theme.accent)
                    Text("В листе ожидания: \(vm.waitlist.count)")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(theme.textPrimary)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(theme.textMuted)
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(theme.backgroundCard, in: RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(theme.accent.opacity(0.25), lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(CLPressStyle(scale: 0.98))
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .accessibilityLabel("В листе ожидания: \(vm.waitlist.count). Открыть список")
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        pickerMonth = vm.selectedDate
                        showMonthPicker = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(vm.relativeDayLabel)
                                .foregroundColor(theme.accent)
                            Text("· \(monthTitle)")
                                .foregroundColor(theme.textSecondary)
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Выбрать месяц")

                    Text(vm.selectedDateFormatted)
                        .font(.system(size: 27, weight: .bold, design: .rounded))
                        .foregroundColor(theme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }

                Spacer(minLength: 8)
                shareWindowsButton
                HeaderBellButton()
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .sheet(isPresented: $showShareWindows) {
            FWShareSheet()
                .environment(\.theme, theme)
        }
        .sheet(isPresented: $showMonthPicker) {
            MonthPickerView(
                selectedDate: $vm.selectedDate,
                pickerMonth: $pickerMonth,
                dates: vm.dates,
                theme: theme
            )
        }
    }

    private var monthTitle: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "LLLL yyyy"
        formatter.locale = Locale(identifier: "ru_RU")
        return capitalizedFirst(formatter.string(from: vm.selectedDate))
    }

    private var dateStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(vm.dates, id: \.self) { date in
                        DateCapsule(
                            date: date,
                            isSelected: vm.selectedDate.isSameDay(as: date),
                            isToday: vm.isToday(date),
                            isBlocked: vm.isBlocked(date),
                            loadCount: vm.dayCount(for: date),
                            theme: theme
                        ) {
                            HapticManager.selection()
                            withAnimation(reduceMotion ? nil : DS.springSnappy) {
                                vm.selectedDate = date
                            }
                        }
                        .id(date)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 5)
            }
            .frame(height: 76)
            .background(theme.backgroundDeep.opacity(0.95))
            .onAppear {
                proxy.scrollTo(vm.selectedDate, anchor: .center)
            }
            .onChange(of: vm.selectedDate) { _, newDate in
                withAnimation(reduceMotion ? nil : DS.springSnappy) {
                    proxy.scrollTo(newDate, anchor: .center)
                }
            }
        }
    }

    private var summaryCard: some View {
        TimelineView(.everyMinute) { context in
            let nextAppointment = vm.isToday ? vm.nextAppointment(at: context.date) : nil
            let revenue = vm.appointments.reduce(0) { $0 + $1.price }
            let freeMinutes = vm.freeMinutes(at: context.date)

            BBGlassCard {
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 12) {
                        summaryMetric(
                            value: "\(vm.appointments.count)",
                            label: ruPlural(vm.appointments.count, "запись", "записи", "записей"),
                            color: theme.textPrimary
                        )
                        verticalDivider
                        summaryMetric(
                            value: formattedRubles(revenue),
                            label: "выручка",
                            color: theme.accent
                        )
                        verticalDivider
                        summaryMetric(
                            value: vm.hoursLabel(minutes: freeMinutes) + " ч",
                            label: "свободно",
                            color: theme.textPrimary
                        )
                    }

                    if let nextAppointment {
                        Divider()
                            .background(theme.borderSubtle)
                            .padding(.vertical, 12)

                        Button {
                            HapticManager.selection()
                            vm.selectedAppointment = nextAppointment
                        } label: {
                            HStack(alignment: .center, spacing: 10) {
                                ZStack {
                                    Circle()
                                        .fill(theme.statusGreen.opacity(0.2))
                                        .frame(width: 16, height: 16)
                                    Circle()
                                        .fill(theme.statusGreen)
                                        .frame(width: 8, height: 8)
                                }

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(vm.countdownText(to: nextAppointment, at: context.date))
                                        .font(.system(size: 12))
                                        .foregroundColor(theme.textSecondary)
                                    Text("\(nextAppointment.time) · \(nextAppointment.clientName ?? "Клиент")")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(theme.textPrimary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(theme.textMuted)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 20)
            .id(vm.selectedDate)
            .transition(reduceMotion
                ? .opacity
                : .opacity.combined(with: .move(edge: .top)))
            .animation(reduceMotion ? .none : DS.springSmooth, value: vm.selectedDate)
        }
    }

    private var verticalDivider: some View {
        Rectangle()
            .fill(theme.borderSubtle)
            .frame(width: 1, height: 42)
    }

    private func summaryMetric(value: String, label: String, color: Color) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundColor(color)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .contentTransition(reduceMotion ? .identity : .numericText())
            Text(label)
                .font(.system(size: 12))
                .foregroundColor(theme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }

    private var dayContent: some View {
        ZStack {
            if let error = vm.scheduleError, !vm.isLoading {
                VStack(spacing: 8) {
                    Text("Не удалось загрузить расписание")
                        .font(.headline)
                    Text(error)
                        .font(.footnote)
                        .foregroundColor(theme.textSecondary)
                    Button("Повторить") {
                        Task { await vm.loadSelectedDayData() }
                    }
                }
                .multilineTextAlignment(.center)
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                loadedDayContent
            }

            if vm.isLoading {
                Group {
                    if reduceMotion {
                        Image(systemName: "hourglass")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(theme.accent)
                    } else {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: theme.accent))
                    }
                }
                .padding(12)
                .background(.ultraThinMaterial, in: Circle())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 12)
                .padding(.trailing, 20)
                .allowsHitTesting(false)
                .accessibilityLabel("Обновление расписания")
            }
        }
    }

    @ViewBuilder
    private var loadedDayContent: some View {
        if vm.isBlocked(vm.selectedDate) {
            // Выходной: карточка сверху, остальное место — распорка
            VStack(spacing: 0) {
                EmptyDayCard(
                    theme: theme,
                    isDayOff: true,
                    bookingLink: vm.bookingLink,
                    onShare: shareBookingLink,
                    onCreate: openManualAppointment
                )
                .padding(.horizontal, 20)
                .padding(.top, 12)

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            // Обычный день: сразу сетка, без карточки «День свободен»
            timelineView
        }
    }

    // Заголовок диалога удаления — текст заметки
    private var snNoteDeleteTitle: String {
        let text = snNotePendingDeletion?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "Удалить заметку?" : text
    }

    private var timelineView: some View {
        TimelineView(.everyMinute) { context in
            ScrollViewReader { proxy in
                ScrollView {
                    ZStack(alignment: .topLeading) {
                        hoursColumn
                        freeWindowsLayer(at: context.date)
                        appointmentsLayer(at: context.date)
                        notesLayer
                        if vm.isToday && vm.containsTimelineTime(context.date) {
                            Color.clear
                                .frame(width: 1, height: 1)
                                .position(
                                    x: timelineGutter,
                                    y: vm.positionForTime(dateStringForClock(context.date))
                                )
                                .id("schedule-now-line")
                                .allowsHitTesting(false)
                            currentTimeLayer(at: context.date)
                        }
                    }
                    .frame(
                        height: CGFloat(max(vm.timelineEndHour - vm.timelineStartHour, 1)) * timelineHourHeight
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
                    .padding(.bottom, 110)
                }
                .onAppear {
                    scrollToCurrentTime(proxy: proxy)
                }
                .onChange(of: vm.selectedDate) { _, _ in
                    scrollToCurrentTime(proxy: proxy)
                }
            }
        }
    }

    private var hoursColumn: some View {
        VStack(spacing: 0) {
            ForEach(vm.hourSlots(), id: \.self) { hour in
                HStack(alignment: .top, spacing: 12) {
                    Text(String(format: "%02d:00", hour))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(theme.textMuted.opacity(0.8))
                        .frame(width: 42, alignment: .trailing)

                    Rectangle()
                        .fill(theme.borderSubtle)
                        .frame(height: 1)
                }
                .frame(height: timelineHourHeight, alignment: .topLeading)
                // Строка часа делится на две зоны нажатия: верхняя HH:00, нижняя HH:30
                .overlay(alignment: .topLeading) {
                    VStack(spacing: 0) {
                        snSlotTapZone(time: String(format: "%02d:00", hour))
                        snSlotTapZone(time: String(format: "%02d:30", hour))
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
        .padding(.leading, 4)
    }

    // Зона нажатия половины часа — визуально пустая, только для тапа
    private func snSlotTapZone(time: String) -> some View {
        Color.clear
            .frame(height: timelineHourHeight / 2)
            .contentShape(Rectangle())
            .onTapGesture {
                HapticManager.selection()
                snTappedTime = time
            }
    }

    private func appointmentsLayer(at date: Date) -> some View {
        GeometryReader { geometry in
            let hourWidth = max(geometry.size.width, 0)

            ForEach(Array(vm.appointments.enumerated()), id: \.element.id) { index, appointment in
                AppointmentBlock(
                    appointment: appointment,
                    theme: theme,
                    hourWidth: hourWidth,
                    height: vm.heightForAppointment(appointment),
                    isPast: appointmentIsPast(appointment, at: date),
                    onOpen: {
                        HapticManager.selection()
                        vm.selectedAppointment = appointment
                    }
                )
                .offset(y: vm.positionForAppointment(appointment))
                .transition(reduceMotion
                    ? .opacity
                    : .opacity.combined(with: .offset(y: 8)))
                .animation(
                    reduceMotion
                        ? .none
                        : DS.springSmooth.delay(Double(index) * 0.03),
                    value: vm.appointments.map(\.id)
                )
                .zIndex(2)
            }
        }
        .padding(.leading, timelineGutter)
    }

    private func freeWindowsLayer(at date: Date) -> some View {
        GeometryReader { geometry in
            let hourWidth = max(geometry.size.width, 0)

            ForEach(vm.freeWindows(at: date)) { window in
                FreeTimeBlock(
                    window: window,
                    theme: theme,
                    hourWidth: hourWidth,
                    height: vm.heightForFreeWindow(window)
                ) {
                    HapticManager.selection()
                    vm.preselectedTime = timeString(fromMinutes: window.startMinute)
                    vm.showNewAppointment = true
                }
                .offset(y: vm.positionForMinutes(window.startMinute))
                .zIndex(1)
            }
        }
        .padding(.leading, timelineGutter)
    }

    private var notesLayer: some View {
        GeometryReader { geometry in
            let hourWidth: CGFloat = max(geometry.size.width, 0)

            ForEach(vm.notes) { note in
                SNNoteBlock(
                    note: note,
                    theme: theme,
                    hourWidth: hourWidth,
                    height: snNoteHeight
                ) {
                    snRequestNoteDeletion(note)
                }
                .offset(y: vm.positionForTime(note.time))
                .transition(reduceMotion
                    ? .opacity
                    : .opacity.combined(with: .offset(y: 8)))
                .animation(
                    reduceMotion ? .none : DS.springSmooth,
                    value: vm.notes.map(\.id)
                )
                .zIndex(3)
            }
        }
        .padding(.leading, timelineGutter)
    }

    // Тап или долгое нажатие на заметку — только диалог подтверждения
    private func snRequestNoteDeletion(_ note: PersonalNote) {
        HapticManager.medium()
        snNotePendingDeletion = note
    }

    private func snDeletePendingNote() {
        guard let note = snNotePendingDeletion else { return }
        snNotePendingDeletion = nil
        HapticManager.success()
        Task { await vm.deleteNote(note) }
    }

    // Тап по половине часа: «Записать клиента» или «Личное дело»
    private func snStartAppointment() {
        guard let time = snTappedTime else { return }
        snTappedTime = nil
        vm.preselectedTime = time
        vm.showNewAppointment = true
    }

    private func snStartNote() {
        guard let time = snTappedTime else { return }
        snTappedTime = nil
        snNoteTime = time
        vm.showNewNote = true
    }

    private func currentTimeLayer(at date: Date) -> some View {
        HStack(spacing: 16) {
            Color.clear
                .frame(width: 42, height: 1)

            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(theme.accent)
                    .frame(height: 2)

                Circle()
                    .fill(theme.accent)
                    .frame(width: 10, height: 10)
                    .offset(x: -5)

                Text(dateStringForClock(date))
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(theme.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .offset(x: 8)
            }
        }
        .frame(height: timelineHourHeight)
        .offset(y: vm.positionForTime(dateStringForClock(date)))
        .zIndex(4)
        .allowsHitTesting(false)
    }

    private func dateStringForClock(_ date: Date) -> String {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
    }

    private func scrollToCurrentTime(proxy: ScrollViewProxy) {
        guard vm.isToday else { return }
        DispatchQueue.main.async {
            withAnimation(reduceMotion ? nil : DS.springSmooth) {
                proxy.scrollTo("schedule-now-line", anchor: UnitPoint(x: 0, y: 0.28))
            }
        }
    }

    private var fabButton: some View {
        Button {
            HapticManager.medium()
            showFabMenu = true
        } label: {
            ZStack {
                Circle()
                    .fill(theme.gradientPrimary)
                    .frame(width: 60, height: 60)
                    .shadow(color: theme.accentGlow, radius: 12, x: 0, y: 6)
                Image(systemName: "plus")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundColor(.white)
            }
            .scaleEffect(isFabPressed ? 0.92 : 1)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    withAnimation(reduceMotion ? nil : DS.springBouncy) {
                        isFabPressed = true
                    }
                }
                .onEnded { _ in
                    withAnimation(reduceMotion ? nil : DS.springBouncy) {
                        isFabPressed = false
                    }
                }
        )
        .confirmationDialog("Добавить", isPresented: $showFabMenu, titleVisibility: .visible) {
            Button("Новая запись") {
                vm.preselectedTime = nil
                vm.showNewAppointment = true
            }
            Button("Личная заметка") {
                vm.preselectedTime = nil
                snNoteTime = nil
                vm.showNewNote = true
            }
            Button("Отмена", role: .cancel) {}
        }
        .sheet(isPresented: $vm.showNewNote) {
            NewNoteView(preselectedTime: snNoteTime, selectedDate: vm.selectedDate, theme: theme) {
                Task { await vm.loadSchedule() }
            }
        }
    }

    private func openManualAppointment() {
        vm.preselectedTime = nil
        vm.showNewAppointment = true
    }

    private func shareBookingLink() {
        guard !vm.bookingLink.isEmpty else { return }
        HapticManager.medium()
        let activityViewController = UIActivityViewController(
            activityItems: [vm.bookingLink],
            applicationActivities: nil
        )
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
            let rootViewController = scene.windows
            .first(where: { $0.isKeyWindow })?
            .rootViewController else { return }

        var presenter = rootViewController
        while let presentedViewController = presenter.presentedViewController {
            presenter = presentedViewController
        }
        presenter.present(activityViewController, animated: true, completion: nil)
    }
}

struct EmptyDayCard: View {
    let theme: AppTheme
    let isDayOff: Bool
    let bookingLink: String
    let onShare: () -> Void
    let onCreate: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isVisible = false

    var body: some View {
        BBGlassCard {
            VStack(spacing: 16) {
                RoundedRectangle(cornerRadius: 18)
                    .fill(theme.accent.opacity(0.14))
                    .frame(width: 56, height: 56)
                    .overlay {
                        Image(systemName: isDayOff ? "moon" : "calendar")
                            .font(.system(size: 25, weight: .medium))
                            .foregroundColor(theme.accent)
                    }

                Text(isDayOff ? "Выходной" : "День свободен")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundColor(theme.textPrimary)

                if isDayOff {
                    Text("Клиенты не видят этот день в онлайн-записи.")
                        .font(.system(size: 14))
                        .foregroundColor(theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 270)
                } else {
                    Text("Записей пока нет. Отправь ссылку клиентам, и они запишутся сами на свободное время.")
                        .font(.system(size: 14))
                        .foregroundColor(theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 270)

                    BBPrimaryButton(
                        title: "Поделиться ссылкой",
                        isDisabled: bookingLink.isEmpty,
                        action: onShare
                    )
                    .environment(\.theme, theme)

                    Button(action: onCreate) {
                        Text("Записать вручную")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(theme.accent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(theme.backgroundInput)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .scaleEffect(isVisible ? 1 : 0.96)
        .opacity(isVisible ? 1 : 0)
        .transaction { transaction in
            if reduceMotion {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : DS.springBouncy) {
                isVisible = true
            }
        }
    }
}

fileprivate struct FreeTimeBlock: View {
    let window: ScheduleFreeWindow
    let theme: AppTheme
    let hourWidth: CGFloat
    let height: CGFloat
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHighlighted = false

    private var snFreeLabel: String {
        let start = timeString(fromMinutes: window.startMinute)
        let end = timeString(fromMinutes: window.endMinute)
        return "Свободно \(start)–\(end)"
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Пунктирная область окна не перехватывает тапы — они уходят в зоны часов
            RoundedRectangle(cornerRadius: 16)
                .fill(isHighlighted ? theme.accent.opacity(0.1) : Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(
                            theme.borderSubtle,
                            style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                        )
                )
                .allowsHitTesting(false)

            HStack(spacing: 8) {
                Text(snFreeLabel)
                    .font(.system(size: 13))
                    .foregroundColor(theme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .allowsHitTesting(false)

                Spacer(minLength: 4)
                    .allowsHitTesting(false)

                Button {
                    isHighlighted = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        isHighlighted = false
                    }
                    action()
                } label: {
                    Text("+ Записать")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(theme.accent)
                        .lineLimit(1)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .frame(width: hourWidth, height: 44, alignment: .leading)
        }
        .frame(width: hourWidth, height: height, alignment: .topLeading)
        .animation(reduceMotion ? .none : DS.springMicro, value: isHighlighted)
    }
}

struct AppointmentBlock: View {
    let appointment: Appointment
    let theme: AppTheme
    let hourWidth: CGFloat
    let height: CGFloat
    let isPast: Bool
    let onOpen: () -> Void

    private var isMuted: Bool {
        isPast || appointment.status == .completed || appointment.status == .cancelled
    }

    private var stripeColor: Color {
        if appointment.status == .noShow { return theme.statusRed }
        if isMuted { return theme.textMuted }
        return appointment.status == .pending ? theme.statusYellow : theme.accent
    }

    private var backgroundColor: Color {
        if isMuted { return theme.backgroundCard }
        if appointment.status == .pending { return theme.statusYellow.opacity(0.12) }
        return theme == .platinum ? theme.backgroundCard : theme.accent.opacity(0.14)
    }

    private var borderColor: Color {
        if isMuted { return theme.borderSubtle }
        if appointment.status == .pending { return theme.statusYellow }
        return theme.accent.opacity(0.28)
    }

    private var borderStyle: StrokeStyle {
        if !isMuted && appointment.status == .pending {
            return StrokeStyle(lineWidth: 1, dash: [4, 3])
        }
        return StrokeStyle(lineWidth: 1)
    }

    /// Отметка о подтверждении из напоминания в Telegram
    private var showsClientConfirmed: Bool {
        appointment.clientConfirmed == true && appointment.status != .cancelled
    }

    var body: some View {
        Button(action: onOpen) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(stripeColor)
                    .frame(width: 4)
                    .padding(.vertical, 9)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 8) {
                        HStack(spacing: 5) {
                            if isMuted && appointment.status != .noShow {
                                Text("✓")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundColor(theme.textSecondary)
                            }

                            Text(appointment.clientName ?? "Клиент")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(theme.textPrimary)
                                .lineLimit(1)

                            if showsClientConfirmed {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(theme.statusGreen)
                                    .accessibilityLabel("Клиентка подтвердила")
                            }

                            if appointment.status == .noShow {
                                statusBadge(text: "не пришла", color: theme.statusRed)
                            } else if appointment.status == .pending {
                                statusBadge(text: "ждёт подтверждения", color: theme.statusYellow)
                            }
                        }
                        .layoutPriority(1)

                        Spacer(minLength: 4)

                        Text(formattedRubles(appointment.price))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(theme.textPrimary)
                            .lineLimit(1)
                    }

                    HStack(spacing: 0) {
                        Text("\(appointment.time)–\(appointmentEndTime(appointment))")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(theme.textPrimary)
                        Text(" · ")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(theme.textSecondary)
                        Text(appointment.procedure)
                            .font(.system(size: 12.5))
                            .foregroundColor(theme.textSecondary)
                            .lineLimit(1)
                    }

                }
                .padding(.leading, 14)
                .padding(.trailing, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(width: hourWidth, height: height)
            .background(RoundedRectangle(cornerRadius: 16).fill(backgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(borderColor, style: borderStyle)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(CLPressStyle(scale: 0.98))
        .opacity(isMuted ? 0.62 : 1)
    }

    private func statusBadge(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.15))
            .clipShape(Capsule())
    }
}

struct AppointmentDetailSheet: View {
    let appointment: Appointment
    let theme: AppTheme
    let onCancel: () -> Void
    var onEdit: (() -> Void)? = nil
    var onStatusChange: ((AppointmentStatus) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var isConfirming = false
    @State private var statusUpdateError: String?
    // Добавление в Календарь iPhone
    @State private var isAddingToCalendar = false
    @State private var isInCalendar = false
    @State private var showCalendarDenied = false
    @State private var showCalendarFailed = false
    @State private var calendarToast: String? = nil
    // Абонемент, который предложим списать после завершения визита
    @State private var passWriteOffTarget: ClientPass? = nil
    @State private var passToWriteOff: ClientPass? = nil

    private var clientInitials: String {
        let name = (appointment.clientName ?? "К").trimmingCharacters(in: .whitespaces)
        let parts = name.split(separator: " ")
        let first = parts.first.map { String($0.prefix(1)) } ?? "К"
        let second = parts.count > 1 ? String(parts[1].prefix(1)) : ""
        return (first + second).uppercased()
    }

    private var statusTitle: String {
        switch appointment.status {
        case .confirmed: return "Подтверждена"
        case .pending: return "Ждёт подтверждения"
        case .completed: return "Визит состоялся"
        case .cancelled: return "Отменена"
        case .noShow: return "Не пришла"
        }
    }

    private var statusColor: Color {
        switch appointment.status {
        case .confirmed: return theme.statusGreen
        case .pending: return theme.statusYellow
        case .completed, .cancelled: return theme.textMuted
        case .noShow: return theme.statusRed
        }
    }

    private var appointmentWhen: String {
        let date: String
        if let startDate = appointmentStartDate(appointment) {
            let formatter = DateFormatter()
            formatter.dateFormat = "EEE, d MMMM"
            formatter.locale = Locale(identifier: "ru_RU")
            date = capitalizedFirst(formatter.string(from: startDate))
        } else {
            date = appointment.appointmentDate
        }
        return "\(date) · \(appointment.time)–\(appointmentEndTime(appointment))"
    }

    private var canCancel: Bool {
        appointment.status != .completed && appointment.status != .cancelled && appointment.status != .noShow
    }

    /// Строка подтверждения нужна только для будущих неотменённых записей
    private var showsConfirmationRow: Bool {
        guard appointment.status != .cancelled else { return false }
        guard let start: Date = appointmentStartDate(appointment) else { return false }
        return start > Date()
    }

    private var isClientConfirmed: Bool {
        appointment.clientConfirmed == true
    }

    /// Кнопку показываем только у неотменённых записей
    private var showsCalendarButton: Bool {
        appointment.status != .cancelled
    }

    @MainActor
    private var isAlreadyInCalendar: Bool {
        isInCalendar || CALExporter.shared.isAdded(appointment)
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 18) {
                    clientHeader

                    if appointment.status == .pending {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "bell.badge")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(theme.statusYellow)
                            Text("Клиентка записалась сама по ссылке. Подтверди, и ей придёт сообщение в Telegram.")
                                .font(.system(size: 13))
                                .foregroundColor(theme.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.statusYellow.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 16))

                        BBPrimaryButton(
                            title: isConfirming ? "Подтверждение..." : "Подтвердить запись",
                            isLoading: isConfirming,
                            action: confirmPending
                        )
                        .environment(\.theme, theme)
                    }

                    if showsConfirmationRow {
                        confirmationCard
                    }

                    detailsCard
                    actionButtons
                }
                .padding(20)
            }
            .background(theme.backgroundDeep)
            .navigationTitle("Детали записи")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Закрыть") { dismiss() }
                        .foregroundColor(theme.accent)
                }
            }
        }
        .alert(
            "Не удалось изменить статус",
            isPresented: Binding(
                get: { statusUpdateError != nil },
                set: { isPresented in
                    if !isPresented { statusUpdateError = nil }
                }
            )
        ) {
            Button("Понятно", role: .cancel) {
                statusUpdateError = nil
            }
        } message: {
            Text(statusUpdateError ?? "Повторите попытку позже")
        }
        .alert("Нет доступа к Календарю", isPresented: $showCalendarDenied) {
            Button("Открыть настройки") { openIphoneSettings() }
            Button("Понятно", role: .cancel) {}
        } message: {
            Text("Разрешите доступ: Настройки → Конфиденциальность → Календари → Solvo Beauty")
        }
        .alert("Не получилось добавить", isPresented: $showCalendarFailed) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text("Не получилось добавить, попробуйте ещё раз")
        }
        .confirmationDialog(
            "Списать сеанс из абонемента?",
            isPresented: Binding(
                get: { passWriteOffTarget != nil },
                set: { if !$0 { passWriteOffTarget = nil; passToWriteOff = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Списать") { writeOffPass() }
            Button("Не списывать", role: .cancel) {
                passWriteOffTarget = nil
                passToWriteOff = nil
                finishStatusChange(.completed)
            }
        } message: {
            if let pass: ClientPass = passWriteOffTarget {
                Text("\(pass.name): осталось \(pass.remaining) из \(pass.total).")
            }
        }
        .overlay(alignment: .bottom) {
            if let calendarToast = calendarToast {
                Text(calendarToast)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(theme.textPrimary)
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .background(theme.backgroundCard, in: Capsule())
                    .overlay(Capsule().stroke(theme.borderSubtle, lineWidth: 1))
                    .padding(.bottom, 28)
                    .transition(.opacity)
            }
        }
    }

    private var clientHeader: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(theme.gradientPrimary)
                    .frame(width: 52, height: 52)
                Text(clientInitials)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(appointment.clientName ?? "Клиент")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(theme.textPrimary)
                    .lineLimit(1)
                Text(appointment.clientPhone ?? "Телефон не указан")
                    .font(.system(size: 13.5))
                    .foregroundColor(theme.textSecondary)
                    .lineLimit(1)
                statusBadge
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 4)
    }

    private var statusBadge: some View {
        Text(statusTitle)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(statusColor)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(statusColor.opacity(0.14))
            .clipShape(Capsule())
    }

    private var detailsCard: some View {
        VStack(spacing: 0) {
            detailRow(title: "Когда", value: appointmentWhen)
            Divider()
                .background(theme.borderSubtle)
                .padding(.horizontal, 14)
            detailRow(
                title: "Услуги и цена",
                value: "\(appointment.procedure) · \(formattedRubles(appointment.price))"
            )
            Divider()
                .background(theme.borderSubtle)
                .padding(.horizontal, 14)
            HStack {
                Text("Итого")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(theme.textSecondary)
                Spacer()
                Text(formattedRubles(appointment.price))
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundColor(theme.accent)
            }
            .padding(14)
        }
        .background(theme.backgroundInput)
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }

    /// Подтверждение записи из напоминания в Telegram
    private var confirmationCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(isClientConfirmed ? "✅ Клиентка подтвердила запись" : "Клиентка ещё не подтвердила")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(isClientConfirmed ? theme.statusGreen : theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            Text("Подтверждение приходит из напоминания в Telegram")
                .font(.system(size: 12))
                .foregroundColor(theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.backgroundInput, in: RoundedRectangle(cornerRadius: 16))
    }

    private var actionButtons: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                if let onEdit = onEdit {
                    Button {
                        onEdit()
                        dismiss()
                    } label: {
                        actionButtonLabel(icon: "pencil", title: "Редактировать", color: theme.accent)
                    }
                    .buttonStyle(.plain)
                }

                Menu {
                    ForEach(
                        AppointmentStatus.allCases.filter { $0 != appointment.status },
                        id: \.self
                    ) { status in
                        Button {
                            updateStatus(status)
                        } label: {
                            HStack {
                                Circle()
                                    .fill(Color(hex: status.hexColor))
                                    .frame(width: 10, height: 10)
                                Text(status.displayName)
                            }
                        }
                    }
                } label: {
                    actionButtonLabel(icon: "arrow.triangle.swap", title: "Статус", color: theme.accent)
                }
            }

            if showsCalendarButton {
                Button {
                    addToCalendar()
                } label: {
                    actionButtonLabel(
                        icon: isAlreadyInCalendar ? "checkmark" : "calendar.badge.plus",
                        title: isAlreadyInCalendar ? "В Календаре" : "Добавить в Календарь",
                        color: isAlreadyInCalendar ? theme.statusGreen : theme.accent
                    )
                }
                .buttonStyle(CLPressStyle(scale: 0.98))
                .disabled(isAlreadyInCalendar || isAddingToCalendar)
                .opacity(isAlreadyInCalendar ? 0.6 : 1)
            }

            if canCancel {
                Button {
                    onCancel()
                    dismiss()
                } label: {
                    actionButtonLabel(icon: "xmark.circle", title: "Отменить запись", color: theme.statusRed)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func actionButtonLabel(icon: String, title: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundColor(color)
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .background(theme.backgroundInput)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func detailRow(title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(theme.textSecondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(theme.textPrimary)
                .multilineTextAlignment(.trailing)
        }
        .padding(14)
    }

    private func confirmPending() {
        guard !isConfirming else { return }
        isConfirming = true
        updateStatus(.confirmed)
    }

    // MARK: - Календарь iPhone

    private func addToCalendar() {
        guard !isAddingToCalendar else { return }
        isAddingToCalendar = true
        Task { @MainActor in
            let result: CALResult = await CALExporter.shared.add(appointment)
            isAddingToCalendar = false
            switch result {
            case .added:
                isInCalendar = true
                HapticManager.success()
                showCalendarToast("Добавлено в Календарь iPhone")
            case .alreadyAdded:
                isInCalendar = true
            case .denied:
                HapticManager.warning()
                showCalendarDenied = true
            case .failed:
                HapticManager.error()
                showCalendarFailed = true
            }
        }
    }

    private func showCalendarToast(_ text: String) {
        withAnimation { calendarToast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation { calendarToast = nil }
        }
    }

    private func openIphoneSettings() {
        if let url: URL = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func updateStatus(_ status: AppointmentStatus) {
        Task { @MainActor in
            do {
                try await APIClient.shared.updateAppointmentStatus(id: appointment.id, status: status)
                isConfirming = false
                // Визит состоялся — спросим, списать ли сеанс из абонемента
                if status == .completed, let pass: ClientPass = await activePass() {
                    passToWriteOff = pass
                    passWriteOffTarget = pass
                    return
                }
                finishStatusChange(status)
            } catch {
                isConfirming = false
                statusUpdateError = error.localizedDescription
            }
        }
    }

    /// Ближайший абонемент с неиспользованными сеансами
    private func activePass() async -> ClientPass? {
        guard let resp: ClientPassesResponse = try? await APIClient.shared.request(
            .clientPasses(clientId: appointment.clientId),
            as: ClientPassesResponse.self
        ) else { return nil }
        return resp.passes.first(where: { $0.remaining > 0 })
    }

    /// Списать сеанс из абонемента: сервер возвращает обновлённый абонемент
    private func writeOffPass() {
        guard let pass: ClientPass = passToWriteOff else {
            finishStatusChange(.completed)
            return
        }
        passWriteOffTarget = nil
        passToWriteOff = nil
        Task { @MainActor in
            if let _: ClientPass = try? await APIClient.shared.request(
                .usePass(id: pass.id),
                as: ClientPass.self
            ) {
                HapticManager.success()
            }
            finishStatusChange(.completed)
        }
    }

    private func finishStatusChange(_ status: AppointmentStatus) {
        onStatusChange?(status)
        dismiss()
    }
}

// MARK: - Лист ожидания

/// Значок и подпись статуса записи в листе ожидания
private struct WLStatusBadge: View {
    let title: String
    let color: Color

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(color.opacity(0.14), in: Capsule())
    }
}

/// Список клиенток, которые ждут свободного окна в выбранный день
struct WLDaySheet: View {
    let entries: [WaitlistEntry]
    let dayTitle: String
    let theme: AppTheme
    let onRemove: (WaitlistEntry) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var pendingDeletion: WaitlistEntry? = nil

    var body: some View {
        ZStack {
            theme.backgroundDeep.ignoresSafeArea()

            VStack(spacing: 0) {
                header
                hint
                list
            }
        }
        .confirmationDialog(
            "Убрать из листа ожидания?",
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Убрать", role: .destructive) {
                guard let entry: WaitlistEntry = pendingDeletion else { return }
                pendingDeletion = nil
                onRemove(entry)
            }
            Button("Отмена", role: .cancel) {
                pendingDeletion = nil
            }
        } message: {
            if let entry: WaitlistEntry = pendingDeletion {
                Text(wlDisplayName(entry))
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Лист ожидания")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundColor(theme.textPrimary)
                Text(dayTitle)
                    .font(.system(size: 13))
                    .foregroundColor(theme.textMuted)
            }
            Spacer(minLength: 8)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(theme.textMuted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
    }

    private var hint: some View {
        Text("Клиентка сама выберет свободное окно — вам придёт уведомление. Предложите время вручную: если клиентка в Telegram — бот спросит подтверждение, иначе позвоните.")
            .font(.system(size: 13))
            .foregroundColor(theme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 8)
    }

    private var list: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 10) {
                ForEach(entries) { entry in
                    wlRow(entry)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 30)
        }
    }

    private func wlRow(_ entry: WaitlistEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(wlDisplayName(entry))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(theme.textPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(wlSubtitle(entry))
                        .font(.system(size: 13))
                        .foregroundColor(theme.textMuted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                wlBadge(entry)
                wlMenu(entry)
            }
            wlStatusText(entry)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.backgroundCard, in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(theme.borderSubtle, lineWidth: 1)
        )
    }

    /// Меню строки: позвонить и убрать из листа ожидания
    private func wlMenu(_ entry: WaitlistEntry) -> some View {
        Menu {
            if let phone: String = wlRawPhone(entry) {
                Button {
                    wlCall(phone)
                } label: {
                    Label("Позвонить", systemImage: "phone.fill")
                }
            }
            Button(role: .destructive) {
                HapticManager.medium()
                pendingDeletion = entry
            } label: {
                Label("Убрать из листа ожидания", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(theme.accent)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
    }

    @ViewBuilder
    private func wlBadge(_ entry: WaitlistEntry) -> some View {
        switch entry.status {
        case "offered":
            WLStatusBadge(title: "Окно предложено", color: theme.statusYellow)
        case "master_notified":
            WLStatusBadge(title: "Нет Telegram", color: theme.statusRed)
        default:
            WLStatusBadge(title: "Ждёт окна", color: theme.accent)
        }
    }

    /// Текст статуса: ждём окна / предложили / нет Telegram
    private func wlStatusMessage(_ entry: WaitlistEntry) -> String {
        let time: String = (entry.offeredTime ?? "").trimmingCharacters(in: .whitespaces)
        switch entry.status {
        case "offered":
            return time.isEmpty
                ? "Предложили окно — ждём ответа"
                : "Предложили \(time) — ждём ответа"
        case "master_notified":
            return time.isEmpty
                ? "Нет Telegram — позвоните клиентке"
                : "Нет Telegram — позвоните, окно \(time)"
        default:
            return ""
        }
    }

    private func wlStatusColor(_ entry: WaitlistEntry) -> Color {
        switch entry.status {
        case "offered": return theme.statusYellow
        case "master_notified": return theme.statusRed
        default: return theme.textMuted
        }
    }

    private func wlStatusText(_ entry: WaitlistEntry) -> some View {
        WLStatusLine(
            text: wlStatusMessage(entry),
            color: wlStatusColor(entry),
            theme: theme,
            phone: wlRawPhone(entry)
        )
    }

    private func wlCall(_ phone: String) {
        let digits: String = phone.filter { $0.isNumber }
        guard !digits.isEmpty else { return }
        let plus: String = phone.trimmingCharacters(in: .whitespaces).hasPrefix("+") ? "+" : ""
        guard let url: URL = URL(string: "tel:\(plus)\(digits)") else { return }
        HapticManager.light()
        openURL(url)
    }
}

/// Строка статуса листа ожидания с кнопкой звонка
private struct WLStatusLine: View {
    let text: String
    let color: Color
    let theme: AppTheme
    let phone: String?

    var body: some View {
        HStack(spacing: 8) {
            if !text.isEmpty {
                Text(text)
                    .font(.system(size: 13))
                    .foregroundColor(color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if let phone, !phone.isEmpty {
                Button {
                    call()
                } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(theme.accent)
                        .frame(width: 44, height: 44)
                        .background(theme.accent.opacity(0.12), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(CLPressStyle(scale: 0.9))
                .accessibilityLabel("Позвонить клиентке")
            }
        }
    }

    private func call() {
        let digits: String = (phone ?? "").filter { $0.isNumber }
        guard !digits.isEmpty else { return }
        let plus: String = (phone ?? "").trimmingCharacters(in: .whitespaces).hasPrefix("+") ? "+" : ""
        guard let url: URL = URL(string: "tel:\(plus)\(digits)") else { return }
        HapticManager.light()
        UIApplication.shared.open(url)
    }
}

// MARK: - Вспомогательное

private func wlDisplayName(_ entry: WaitlistEntry) -> String {
    let name: String = (entry.clientName ?? "").trimmingCharacters(in: .whitespaces)
    return name.isEmpty ? "Клиентка" : name
}

private func wlSubtitle(_ entry: WaitlistEntry) -> String {
    var parts: [String] = []
    let procedure: String = (entry.procedure ?? "").trimmingCharacters(in: .whitespaces)
    if !procedure.isEmpty { parts.append(procedure) }
    let pref: String = (entry.prefLabel ?? entry.pref ?? "").trimmingCharacters(in: .whitespaces)
    if !pref.isEmpty { parts.append(pref) }
    if parts.isEmpty { return "Без пожеланий" }
    return parts.joined(separator: " · ")
}

/// Телефон как есть — чтобы в `tel:` сохранить плюс и пробелы
private func wlRawPhone(_ entry: WaitlistEntry) -> String? {
    let phone: String = (entry.clientPhone ?? "").trimmingCharacters(in: .whitespaces)
    return phone.isEmpty ? nil : phone
}

struct DateCapsule: View {
    let date: Date
    let isSelected: Bool
    let isToday: Bool
    let isBlocked: Bool
    let loadCount: Int
    let theme: AppTheme
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var dayName: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE"
        formatter.locale = Locale(identifier: "ru_RU")
        return formatter.string(from: date).uppercased()
    }

    private var dayNumber: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "d"
        return formatter.string(from: date)
    }

    private var pointCount: Int {
        switch loadCount {
        case 1...2: return 1
        case 3...4: return 2
        case 5...: return 3
        default: return 0
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Text(dayName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isSelected ? .white : theme.textMuted)

                Text(dayNumber)
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .foregroundColor(numberColor)

                HStack(spacing: 3) {
                    ForEach(0..<pointCount, id: \.self) { _ in
                        Circle()
                            .fill(isSelected ? .white : theme.accent)
                            .frame(width: 4, height: 4)
                    }
                }
                .frame(height: 4)
            }
            .frame(width: 46, height: 66)
            .background(
                RoundedRectangle(cornerRadius: 18)
                    .fill(isSelected ? AnyShapeStyle(theme.gradientPrimary) : AnyShapeStyle(Color.clear))
            )
            .shadow(color: isSelected ? theme.accentGlow : .clear, radius: 10, y: 4)
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(CLPressStyle(scale: 0.95))
        .animation(reduceMotion ? .none : DS.springSnappy, value: isSelected)
    }

    private var numberColor: Color {
        if isSelected { return .white }
        if isBlocked { return theme.textMuted }
        if isToday { return theme.accent }
        return theme.textPrimary
    }
}

extension Date {
    func isSameDay(as other: Date) -> Bool {
        Calendar.current.isDate(self, inSameDayAs: other)
    }
}

struct MonthPickerView: View {
    @Binding var selectedDate: Date
    @Binding var pickerMonth: Date
    let dates: [Date]
    let theme: AppTheme
    @Environment(\.dismiss) private var dismiss

    private let calendar = Calendar.current
    private let months = Array(1...12)

    private var currentYear: Int {
        calendar.component(.year, from: pickerMonth)
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                HStack(spacing: 20) {
                    Button {
                        if let d = calendar.date(byAdding: .year, value: -1, to: pickerMonth) {
                            pickerMonth = d
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(theme.accent)
                    }

                    Text("\(String(currentYear))")
                        .font(DS.titleSmall)
                        .foregroundColor(theme.textPrimary)

                    Button {
                        if let d = calendar.date(byAdding: .year, value: 1, to: pickerMonth) {
                            pickerMonth = d
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(theme.accent)
                    }
                }

                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 12) {
                    ForEach(months, id: \.self) { m in
                        Button {
                            if let target = findFirstOfMonth(month: m, year: currentYear) {
                                selectedDate = calendar.startOfDay(for: target)
                            }
                            dismiss()
                        } label: {
                            Text(monthName(m))
                                .font(DS.body)
                                .foregroundColor(monthColor(m))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(monthBg(m))
                                .cornerRadius(DS.r12)
                        }
                    }
                }
                .padding(.horizontal, 20)

                Spacer()
            }
            .padding(.top, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.backgroundDeep.ignoresSafeArea())
            .navigationTitle("Выберите месяц")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Готово") { dismiss() }
                        .foregroundColor(theme.accent)
                }
            }
        }
    }

    private func findFirstOfMonth(month: Int, year: Int) -> Date? {
        dates.first { d in
            calendar.component(.month, from: d) == month &&
            calendar.component(.year, from: d) == year &&
            calendar.component(.day, from: d) == 1
        } ?? dates.first { d in
            calendar.component(.month, from: d) == month &&
            calendar.component(.year, from: d) == year
        }
    }

    private func monthName(_ m: Int) -> String {
        let months = ["","Янв","Фев","Мар","Апр","Май","Июн","Июл","Авг","Сен","Окт","Ноя","Дек"]
        return months[m]
    }

    private func monthColor(_ m: Int) -> Color {
        let curMonth = calendar.component(.month, from: selectedDate)
        let curYear = calendar.component(.year, from: selectedDate)
        if m == curMonth && currentYear == curYear { return .white }
        return theme.textPrimary
    }

    private func monthBg(_ m: Int) -> some View {
        let curMonth = calendar.component(.month, from: selectedDate)
        let curYear = calendar.component(.year, from: selectedDate)
        if m == curMonth && currentYear == curYear {
            return AnyView(theme.gradientPrimary)
        }
        return AnyView(Color.clear)
    }
}

struct SNNoteBlock: View {
    let note: PersonalNote
    let theme: AppTheme
    let hourWidth: CGFloat
    let height: CGFloat
    let onOpen: () -> Void

    // Бирюзовый = личное, отличается от записей (у записей — акцент темы)
    private var snNoteTint: Color { Color(hex: "#4ECDC4") }

    var body: some View {
        Button(action: onOpen) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(snNoteTint)
                    .frame(width: 3)
                    .padding(.vertical, 6)

                HStack(spacing: 7) {
                    Image(systemName: "pencil.line")
                        .font(.system(size: 12))
                        .foregroundColor(snNoteTint)

                    Text(note.text)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(theme.textPrimary)
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    Text(note.time)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(theme.textMuted)
                }
                .padding(.leading, 12)
                .padding(.trailing, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: hourWidth, height: height)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(theme.backgroundCard)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(snNoteTint.opacity(0.45), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(CLPressStyle(scale: 0.985))
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45)
                .onEnded { _ in onOpen() }
        )
    }
}

struct NewNoteView: View {
    let selectedDate: Date
    let theme: AppTheme
    let onSaved: () -> Void
    let preselectedTime: String?

    @Environment(\.dismiss) private var dismiss
    @State private var noteText = ""
    @State private var selectedHour = 9
    @State private var selectedMinute = 0
    @State private var isSaving = false

    private let hours = Array(8...22)
    private let minutes = [0, 15, 30, 45]

    init(
        preselectedTime: String? = nil,
        selectedDate: Date,
        theme: AppTheme,
        onSaved: @escaping () -> Void
    ) {
        self.preselectedTime = preselectedTime
        self.selectedDate = selectedDate
        self.theme = theme
        self.onSaved = onSaved
        let resolved = NewNoteView.snResolvedTime(preselectedTime)
        _selectedHour = State(initialValue: resolved.hour)
        _selectedMinute = State(initialValue: resolved.minute)
    }

    // Разбор "HH:mm": час должен быть 8...22, минуты округляются вниз до 0/15/30/45
    private static func snResolvedTime(_ time: String?) -> (hour: Int, minute: Int) {
        guard let time = time, !time.isEmpty else { return (9, 0) }
        let parts = time.split(separator: ":")
        guard let hour = Int(parts.first ?? ""),
              let minute = parts.count > 1 ? Int(parts[1]) : 0,
              (8...22).contains(hour) else { return (9, 0) }

        let roundedMinute: Int
        switch minute {
        case ..<15: roundedMinute = 0
        case ..<30: roundedMinute = 15
        case ..<45: roundedMinute = 30
        default: roundedMinute = 45
        }
        return (hour, roundedMinute)
    }

    private var timeString: String {
        String(format: "%02d:%02d", selectedHour, selectedMinute)
    }

    private var dateString: String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: selectedDate)
    }

    private var dateLabel: String {
        let f = DateFormatter(); f.dateFormat = "d MMMM"; f.locale = Locale(identifier: "ru_RU")
        return f.string(from: selectedDate)
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("ДАТА")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(theme.textMuted)
                            .padding(.horizontal, 4)

                        HStack {
                            Image(systemName: "calendar")
                                .foregroundColor(theme.accent)
                            Text(dateLabel)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(theme.textPrimary)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.backgroundCard)
                        .cornerRadius(12)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("ВРЕМЯ")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(theme.textMuted)
                            .padding(.horizontal, 4)

                        HStack(spacing: 0) {
                            Picker("Час", selection: $selectedHour) {
                                ForEach(hours, id: \.self) { h in
                                    Text(String(format: "%02d", h)).tag(h)
                                }
                            }
                            .pickerStyle(.wheel)
                            .frame(maxWidth: .infinity)
                            .clipped()

                            Text(":")
                                .font(.system(size: 20, weight: .bold))
                                .foregroundColor(theme.textPrimary)

                            Picker("Минуты", selection: $selectedMinute) {
                                ForEach(minutes, id: \.self) { m in
                                    Text(String(format: "%02d", m)).tag(m)
                                }
                            }
                            .pickerStyle(.wheel)
                            .frame(maxWidth: .infinity)
                            .clipped()
                        }
                        .frame(height: 120)
                        .background(theme.backgroundCard)
                        .cornerRadius(12)
                        .colorScheme(theme == .platinum ? .light : .dark)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("ЗАМЕТКА")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(theme.textMuted)
                            .padding(.horizontal, 4)

                        TextField("Что нужно сделать?", text: $noteText, axis: .vertical)
                            .font(.system(size: 15))
                            .foregroundColor(theme.textPrimary)
                            .lineLimit(3...6)
                            .padding(14)
                            .background(theme.backgroundCard)
                            .cornerRadius(12)
                            .tint(theme.accent)
                    }

                    Button {
                        guard !noteText.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                        isSaving = true
                        Task {
                            let req = PersonalNoteCreateRequest(date: dateString, time: timeString, text: noteText)
                            let _ = try? await APIClient.shared.request(.createNote(req), as: MessageResponse.self)
                            await MainActor.run {
                                isSaving = false
                                onSaved()
                                dismiss()
                            }
                        }
                    } label: {
                        if isSaving {
                            ProgressView().progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                        } else {
                            Text("Сохранить заметку")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                        }
                    }
                    .background(
                        noteText.trimmingCharacters(in: .whitespaces).isEmpty
                        ? AnyShapeStyle(Color.gray.opacity(0.3))
                        : AnyShapeStyle(theme.gradientPrimary)
                    )
                    .cornerRadius(16)
                    .disabled(noteText.trimmingCharacters(in: .whitespaces).isEmpty || isSaving)
                }
                .padding(20)
            }
            .background(theme.backgroundDeep.ignoresSafeArea())
            .navigationTitle("Личная заметка")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Отмена") { dismiss() }
                        .foregroundColor(theme.accent)
                }
            }
        }
    }
}

#Preview {
    ScheduleView()
        .environment(\.theme, .pink)
        .environmentObject(NotificationsViewModel())
}