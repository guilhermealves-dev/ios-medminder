import Foundation
import UserNotifications

private struct PendingNotificationSpec: Sendable {
    let identifier: String
    let title: String
    let body: String
    let soundFilename: String?
    let medicationId: String
    let doseTimeId: String
    let step: Int
    let weekday: Int?
    let hour: Int
    let minute: Int
    let doseHour: Int
    let doseMinute: Int
    
    func toRequest(categoryId: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let soundFilename = soundFilename {
            content.sound = UNNotificationSound(named: UNNotificationSoundName(soundFilename))
        } else {
            content.sound = .default
        }
        content.categoryIdentifier = categoryId
        content.userInfo = [
            "medicationId": medicationId,
            "doseTimeId": doseTimeId,
            "step": step,
            "doseHour": doseHour,
            "doseMinute": doseMinute
        ]
        
        var dateComponents = DateComponents()
        if let weekday = weekday {
            dateComponents.weekday = weekday
        }
        dateComponents.hour = hour
        dateComponents.minute = minute
        
        let trigger = UNCalendarNotificationTrigger(dateMatching: dateComponents, repeats: true)
        return UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
    }
}

public final class NotificationManager: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    public static let shared = NotificationManager()
    
    public static let categoryId = "MED_REMINDER_CATEGORY"
    public static let actionTakeId = "ACTION_TAKE"
    public static let actionSnoozeId = "ACTION_SNOOZE"
    public static let actionSkipId = "ACTION_SKIP"
    
    // iOS enforces a hard limit of 64 pending local notifications per app.
    // Reserve 4 slots for refill alerts, snoozes, and test reminders.
    private static let maxScheduledDoseSlots = 60
    
    @MainActor
    private var lastTask: Task<Void, Never>?
    
    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }
    
    @MainActor
    private func enqueueWork(_ operation: @escaping @Sendable () async -> Void) {
        let previous = lastTask
        lastTask = Task {
            await previous?.value
            await operation()
        }
    }
    
    public func requestAuthorization(completion: @escaping @Sendable (Bool) -> Void) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                if granted {
                    self.setupNotificationCategories()
                }
                completion(granted)
            }
        }
    }
    
    public func setupNotificationCategories() {
        let isPt = LanguageManager.shared.currentLanguage == .ptBR
        
        let takeAction = UNNotificationAction(
            identifier: Self.actionTakeId,
            title: isPt ? "Tomar Agora" : "Take Now",
            options: [.foreground]
        )
        
        let snoozeAction = UNNotificationAction(
            identifier: Self.actionSnoozeId,
            title: isPt ? "Adiar (15m)" : "Snooze (15m)",
            options: []
        )
        
        let skipAction = UNNotificationAction(
            identifier: Self.actionSkipId,
            title: isPt ? "Pular" : "Skip",
            options: [.destructive]
        )
        
        let category = UNNotificationCategory(
            identifier: Self.categoryId,
            actions: [takeAction, snoozeAction, skipAction],
            intentIdentifiers: [],
            options: []
        )
        
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }
    
    @MainActor
    public func rescheduleAllReminders(for medications: [Medication]) {
        let isPt = LanguageManager.shared.currentLanguage == .ptBR
        let globalSoundRaw = UserDefaults.standard.string(forKey: "selected_global_sound") ?? "default"
        let globalSound = AlertSound(rawValue: globalSoundRaw) ?? .default
        let maxFollowUps = currentMaxFollowUps()
        
        var allSpecs: [PendingNotificationSpec] = []
        for med in medications where med.isActive {
            allSpecs.append(contentsOf: buildSpecs(
                for: med,
                isPt: isPt,
                globalSound: globalSound,
                maxFollowUps: maxFollowUps
            ))
        }
        
        // Prioritize main dose alarms (step == 0) over follow-up reminders so every medication gets its main alert
        let mainSpecs = allSpecs.filter { $0.step == 0 }
        let nagSpecs = allSpecs.filter { $0.step > 0 }
        let specsToSchedule = Array((mainSpecs + nagSpecs).prefix(Self.maxScheduledDoseSlots))
        
        enqueueWork {
            let center = UNUserNotificationCenter.current()
            let existing = await center.pendingNotificationRequests()
            let oldMedIds = existing
                .filter { $0.identifier.hasPrefix("med-") }
                .map { $0.identifier }
            if !oldMedIds.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: oldMedIds)
            }
            
            for spec in specsToSchedule {
                do {
                    try await center.add(spec.toRequest(categoryId: Self.categoryId))
                } catch {
                    print("Error scheduling reminder \(spec.identifier): \(error.localizedDescription)")
                }
            }
        }
    }
    
    @MainActor
    public func scheduleReminders(for medication: Medication) {
        let isPt = LanguageManager.shared.currentLanguage == .ptBR
        let globalSoundRaw = UserDefaults.standard.string(forKey: "selected_global_sound") ?? "default"
        let globalSound = AlertSound(rawValue: globalSoundRaw) ?? .default
        let maxFollowUps = currentMaxFollowUps()
        let medIdStr = medication.id.uuidString
        
        let rawSpecs = buildSpecs(
            for: medication,
            isPt: isPt,
            globalSound: globalSound,
            maxFollowUps: maxFollowUps
        )
        let mainSpecs = rawSpecs.filter { $0.step == 0 }
        let nagSpecs = rawSpecs.filter { $0.step > 0 }
        let orderedSpecs = mainSpecs + nagSpecs
        
        enqueueWork {
            let center = UNUserNotificationCenter.current()
            let existing = await center.pendingNotificationRequests()
            let toRemove = existing
                .filter { $0.identifier.contains(medIdStr) }
                .map { $0.identifier }
            if !toRemove.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: toRemove)
            }
            
            guard !orderedSpecs.isEmpty else { return }
            
            let remainingExistingCount = existing.count - toRemove.count
            let availableSlots = max(0, Self.maxScheduledDoseSlots - remainingExistingCount)
            for spec in orderedSpecs.prefix(availableSlots) {
                do {
                    try await center.add(spec.toRequest(categoryId: Self.categoryId))
                } catch {
                    print("Error scheduling reminder \(spec.identifier): \(error.localizedDescription)")
                }
            }
        }
    }
    
    @MainActor
    public func cancelNagReminders(for medicationId: UUID, doseTimeId: UUID? = nil) {
        let medIdStr = medicationId.uuidString
        let doseIdStr = doseTimeId?.uuidString
        enqueueWork {
            await Self.performCancelNagReminders(medIdStr: medIdStr, doseIdStr: doseIdStr)
        }
    }
    
    @MainActor
    public func cancelReminders(for medicationId: UUID) {
        let medIdStr = medicationId.uuidString
        enqueueWork {
            let center = UNUserNotificationCenter.current()
            let existing = await center.pendingNotificationRequests()
            let pendingIds = existing
                .filter { $0.identifier.contains(medIdStr) }
                .map { $0.identifier }
            if !pendingIds.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: pendingIds)
            }
            
            let delivered = await center.deliveredNotifications()
            let deliveredIds = delivered
                .filter { $0.request.identifier.contains(medIdStr) }
                .map { $0.request.identifier }
            if !deliveredIds.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: deliveredIds)
            }
        }
    }
    
    @MainActor
    public func fetchPendingDoseNotificationCount(completion: @escaping @Sendable (Int) -> Void) {
        enqueueWork {
            let existing = await UNUserNotificationCenter.current().pendingNotificationRequests()
            let count = existing.filter { $0.identifier.hasPrefix("med-") }.count
            DispatchQueue.main.async {
                completion(count)
            }
        }
    }
    
    public func scheduleRefillAlert(for medication: Medication) {
        guard medication.refillAlertEnabled, medication.currentStock <= medication.refillThreshold else { return }
        
        let isPt = LanguageManager.shared.currentLanguage == .ptBR
        let content = UNMutableNotificationContent()
        content.title = isPt ? "Aviso de Reposição: \(medication.name)" : "Refill Reminder: \(medication.name)"
        content.body = isPt ? "Restam apenas \(Int(medication.currentStock)) doses. Hora de repor o estoque!" : "You only have \(Int(medication.currentStock)) doses remaining. Time to restock!"
        content.sound = .default
        
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)
        let request = UNNotificationRequest(
            identifier: "refill-\(medication.id.uuidString)",
            content: content,
            trigger: trigger
        )
        UNUserNotificationCenter.current().add(request)
    }
    
    // MARK: - Helpers
    
    private func currentMaxFollowUps() -> Int {
        let persistentEnabled = UserDefaults.standard.object(forKey: "persistent_reminders_enabled") == nil
            ? true
            : UserDefaults.standard.bool(forKey: "persistent_reminders_enabled")
        guard persistentEnabled else { return 0 }
        let savedCount = UserDefaults.standard.integer(forKey: "persistent_reminders_count")
        return max(1, min(6, savedCount == 0 ? 4 : savedCount))
    }
    
    private func buildSpecs(
        for medication: Medication,
        isPt: Bool,
        globalSound: AlertSound,
        maxFollowUps: Int
    ) -> [PendingNotificationSpec] {
        guard medication.isActive, medication.frequency != .asNeeded else { return [] }
        
        let effectiveSound = (medication.alertSound != .default) ? medication.alertSound : globalSound
        var specs: [PendingNotificationSpec] = []
        
        // Treat Specific Days with all 7 days selected as daily to save notification slots
        let useDailySchedule: Bool
        switch medication.frequency {
        case .everyday, .everyXHours:
            useDailySchedule = true
        case .specificDays:
            useDailySchedule = medication.selectedDays.count >= 7
        case .asNeeded:
            return []
        }
        
        for dose in medication.doseTimes {
            if useDailySchedule {
                specs.append(makeSpec(
                    medication: medication,
                    dose: dose,
                    weekday: nil,
                    hour: dose.hour,
                    minute: dose.minute,
                    sound: effectiveSound,
                    step: 0,
                    isPt: isPt
                ))
                
                if maxFollowUps > 0 {
                    for step in 1...maxFollowUps {
                        let totalMinutes = dose.hour * 60 + dose.minute + (step * 10)
                        let nagHour = (totalMinutes / 60) % 24
                        let nagMinute = totalMinutes % 60
                        specs.append(makeSpec(
                            medication: medication,
                            dose: dose,
                            weekday: nil,
                            hour: nagHour,
                            minute: nagMinute,
                            sound: effectiveSound,
                            step: step,
                            isPt: isPt
                        ))
                    }
                }
            } else {
                for day in medication.selectedDays.sorted() {
                    specs.append(makeSpec(
                        medication: medication,
                        dose: dose,
                        weekday: day,
                        hour: dose.hour,
                        minute: dose.minute,
                        sound: effectiveSound,
                        step: 0,
                        isPt: isPt
                    ))
                    
                    if maxFollowUps > 0 {
                        for step in 1...maxFollowUps {
                            let totalMinutes = dose.hour * 60 + dose.minute + (step * 10)
                            let dayOffset = totalMinutes / (24 * 60)
                            let nagDay = ((day - 1 + dayOffset) % 7) + 1
                            let nagHour = (totalMinutes / 60) % 24
                            let nagMinute = totalMinutes % 60
                            specs.append(makeSpec(
                                medication: medication,
                                dose: dose,
                                weekday: nagDay,
                                hour: nagHour,
                                minute: nagMinute,
                                sound: effectiveSound,
                                step: step,
                                isPt: isPt
                            ))
                        }
                    }
                }
            }
        }
        
        return specs
    }
    
    private func makeSpec(
        medication: Medication,
        dose: DoseTime,
        weekday: Int?,
        hour: Int,
        minute: Int,
        sound: AlertSound,
        step: Int,
        isPt: Bool
    ) -> PendingNotificationSpec {
        let title: String
        let body: String
        
        if step == 0 {
            title = isPt ? "Hora de tomar \(medication.name)" : "Time for your \(medication.name)"
            body = medication.strength.isEmpty
                ? medication.instruction.localizedTitle
                : "\(medication.strength) • \(medication.instruction.localizedTitle)"
        } else {
            let elapsedMinutes = step * 10
            if isPt {
                title = "Lembrete (\(elapsedMinutes) min): \(medication.name)"
                body = "Você ainda não confirmou sua dose das \(dose.formattedTime). Não esqueça de tomar!"
            } else {
                title = "Reminder (\(elapsedMinutes)m): \(medication.name)"
                body = "You haven't confirmed your dose at \(dose.formattedTime) yet. Don't forget!"
            }
        }
        
        let daySuffix = weekday != nil ? "-day-\(weekday!)" : ""
        let stepSuffix = step > 0 ? "-nag-\(step)" : ""
        let identifier = "med-\(medication.id.uuidString)-\(dose.id.uuidString)\(stepSuffix)\(daySuffix)"
        
        return PendingNotificationSpec(
            identifier: identifier,
            title: title,
            body: body,
            soundFilename: sound.filename,
            medicationId: medication.id.uuidString,
            doseTimeId: dose.id.uuidString,
            step: step,
            weekday: weekday,
            hour: hour,
            minute: minute,
            doseHour: dose.hour,
            doseMinute: dose.minute
        )
    }
    
    private static func performCancelNagReminders(medIdStr: String, doseIdStr: String?) async {
        let center = UNUserNotificationCenter.current()
        
        let delivered = await center.deliveredNotifications()
        let deliveredIds = delivered
            .filter { notif in
                let id = notif.request.identifier
                if let doseIdStr = doseIdStr {
                    return id.contains(medIdStr) && id.contains(doseIdStr)
                }
                return id.contains(medIdStr)
            }
            .map { $0.request.identifier }
        if !deliveredIds.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: deliveredIds)
        }
        
        let pending = await center.pendingNotificationRequests()
        let nagIds = pending
            .filter { req in
                let id = req.identifier
                guard id.contains("-nag-") else { return false }
                if let doseIdStr = doseIdStr {
                    return id.contains(medIdStr) && id.contains(doseIdStr)
                }
                return id.contains(medIdStr)
            }
            .map { $0.identifier }
        if !nagIds.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: nagIds)
        }
    }
    
    // MARK: - UNUserNotificationCenterDelegate
    
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }
    
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        guard let medIdStr = userInfo["medicationId"] as? String,
              let medId = UUID(uuidString: medIdStr) else {
            completionHandler()
            return
        }
        
        let doseTimeIdStr = userInfo["doseTimeId"] as? String
        let doseTimeId = doseTimeIdStr.flatMap { UUID(uuidString: $0) }
        let doseHour = userInfo["doseHour"] as? Int
        let doseMinute = userInfo["doseMinute"] as? Int
        let actionId = response.actionIdentifier
        
        switch actionId {
        case Self.actionTakeId, Self.actionSkipId:
            let targetStatus: DoseStatus = (actionId == Self.actionTakeId) ? .taken : .skipped
            Task { @MainActor in
                let scheduledDate = Self.resolveScheduledDate(hour: doseHour, minute: doseMinute)
                StorageService.shared.recordDose(medicationId: medId, scheduledDate: scheduledDate, status: targetStatus)
                await Self.performCancelNagReminders(medIdStr: medIdStr, doseIdStr: doseTimeId?.uuidString)
                completionHandler()
            }
            
        case Self.actionSnoozeId:
            let snoozeContent = response.notification.request.content.mutableCopy() as! UNMutableNotificationContent
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 15 * 60, repeats: false)
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: snoozeContent, trigger: trigger)
            center.add(request) { _ in
                completionHandler()
            }
            
        default:
            completionHandler()
        }
    }
    
    private static func resolveScheduledDate(hour: Int?, minute: Int?) -> Date {
        let now = Date()
        guard let hour = hour, let minute = minute else { return now }
        let calendar = Calendar.current
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        guard let candidate = calendar.date(from: comps) else { return now }
        // If a nag crossed midnight (e.g. dose 23:50, nag fired at 00:10), attribute to yesterday's dose
        if candidate > now.addingTimeInterval(3600) {
            return calendar.date(byAdding: .day, value: -1, to: candidate) ?? candidate
        }
        return candidate
    }
}
