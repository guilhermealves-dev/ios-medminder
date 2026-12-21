import Foundation

// Standalone persistence tests, run in CI with:
//   swiftc MedMinder/Services/JSONFileStore.swift Tests/JSONFileStoreTests/main.swift -o /tmp/json-store-tests && /tmp/json-store-tests
// They intentionally avoid an XCTest target so the XcodeGen project stays
// exactly as it is; JSONFileStore only depends on Foundation.

struct Item: Codable, Equatable {
    var id: Int
    var name: String
    var createdAt: Date
}

var failures = 0

func check(_ condition: Bool, _ label: String) {
    if condition {
        print("ok - \(label)")
    } else {
        failures += 1
        print("FAIL - \(label)")
    }
}

let fileManager = FileManager.default
let root = fileManager.temporaryDirectory
    .appendingPathComponent("json-store-tests-\(UUID().uuidString)")
try! fileManager.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fileManager.removeItem(at: root) }

func makeStore(_ name: String) -> JSONFileStore<Item> {
    JSONFileStore(directory: root, fileName: name)
}

let sample = [
    Item(id: 1, name: "Dipirona", createdAt: Date(timeIntervalSince1970: 1_700_000_000)),
    Item(id: 2, name: "Vitamina D", createdAt: Date(timeIntervalSince1970: 1_700_100_000)),
]

// 1. First launch: no file -> empty.
do {
    let store = makeStore("empty.json")
    if case .empty = store.load() {
        check(true, "missing file loads as empty")
    } else {
        check(false, "missing file loads as empty")
    }
}

// 2. Legacy schema 1 (bare array) migrates and is rewritten as envelope.
do {
    let url = root.appendingPathComponent("legacy.json")
    let legacyData = try! JSONEncoder().encode(sample)
    try! legacyData.write(to: url)

    let store = makeStore("legacy.json")
    if case .loaded(let items, let migrated) = store.load() {
        check(items == sample, "legacy bare array decodes with same items")
        check(migrated, "legacy load reports migration")
    } else {
        check(false, "legacy bare array decodes")
    }

    try! store.save(sample)
    let rewritten = try! Data(contentsOf: url)
    let object = try! JSONSerialization.jsonObject(with: rewritten) as? [String: Any]
    check(object?["schemaVersion"] as? Int == JSONFileStore<Item>.currentSchemaVersion,
          "save rewrites legacy file with current schemaVersion")
    check(object?["items"] != nil, "rewritten file uses items envelope")

    if case .loaded(let items, let migrated) = makeStore("legacy.json").load() {
        check(items == sample && !migrated, "envelope round-trips without migration")
    } else {
        check(false, "envelope round-trips")
    }
}

// 3. Saving keeps the previous decodable file as backup.
do {
    let store = makeStore("backup.json")
    try! store.save(sample)
    let updated = [Item(id: 3, name: "Novo", createdAt: Date(timeIntervalSince1970: 1_700_200_000))]
    try! store.save(updated)
    check(fileManager.fileExists(atPath: store.backupURL.path), "backup file exists after second save")
    if case .loaded(let items, _) = makeStore("backup.json").load() {
        check(items == updated, "main file holds newest items")
    } else {
        check(false, "main file holds newest items")
    }
}

// 4. Corrupt main file recovers from backup and quarantines the corrupt bytes.
do {
    let store = makeStore("recover.json")
    try! store.save(sample)
    try! store.save(sample) // creates backup with the same content
    let corrupt = Data("{ not json !!!".utf8)
    try! corrupt.write(to: store.fileURL)

    if case .recoveredFromBackup(let items) = makeStore("recover.json").load() {
        check(items == sample, "corrupt main recovers items from backup")
    } else {
        check(false, "corrupt main recovers items from backup")
    }
    let quarantined = try! fileManager.contentsOfDirectory(atPath: root.path)
        .filter { $0.hasPrefix("recover.corrupt-") }
    check(quarantined.count == 1, "corrupt main file was quarantined, not deleted")
    if let name = quarantined.first {
        let bytes = try! Data(contentsOf: root.appendingPathComponent(name))
        check(bytes == corrupt, "quarantined file preserves original corrupt bytes")
    }
}

// 5. Corrupt main with no usable backup: quarantine and report, never
//    silently pretend the data never existed.
do {
    let url = root.appendingPathComponent("hopeless.json")
    try! Data("garbage".utf8).write(to: url)
    if case .corruptedQuarantined(let quarantineURL) = makeStore("hopeless.json").load() {
        check(fileManager.fileExists(atPath: quarantineURL.path),
              "unrecoverable corrupt file is quarantined")
        check(!fileManager.fileExists(atPath: url.path),
              "main path is free for a fresh save after quarantine")
    } else {
        check(false, "unrecoverable corrupt file is quarantined")
    }
}

// 6. Newer schema is left untouched and saving is refused.
do {
    let url = root.appendingPathComponent("future.json")
    let future = Data(#"{"schemaVersion": 99, "items": [{"id": 1, "name": "X", "createdAt": 0}]}"#.utf8)
    try! future.write(to: url)
    let store = makeStore("future.json")
    if case .unsupportedSchema(let version) = store.load() {
        check(version == 99, "newer schema is detected")
    } else {
        check(false, "newer schema is detected")
    }
    do {
        try store.save(sample)
        check(false, "save refuses to overwrite newer schema")
    } catch {
        check(true, "save refuses to overwrite newer schema")
    }
    check((try! Data(contentsOf: url)) == future, "newer-schema file bytes unchanged")
}

// 7. Main file deleted but backup present: recover instead of empty.
do {
    let store = makeStore("orphan.json")
    try! store.save(sample)
    try! store.save(sample)
    try! fileManager.removeItem(at: store.fileURL)
    if case .recoveredFromBackup(let items) = makeStore("orphan.json").load() {
        check(items == sample, "missing main recovers from backup")
    } else {
        check(false, "missing main recovers from backup")
    }
}

// 8. Migration preserves the exact legacy bytes in a permanent backup,
//    even after later saves rotate the regular backup.
do {
    let url = root.appendingPathComponent("migrate.json")
    let legacyData = try! JSONEncoder().encode(sample)
    try! legacyData.write(to: url)
    let store = makeStore("migrate.json")
    _ = store.load()
    try! store.save(sample) // migration write
    check((try! Data(contentsOf: store.legacyBackupURL)) == legacyData,
          "legacy backup preserves exact pre-migration bytes")
    try! store.save([sample[0]]) // later save rotates .bak, not legacy backup
    check((try! Data(contentsOf: store.legacyBackupURL)) == legacyData,
          "legacy backup is never overwritten by later saves")
}

// 9. Real legacy fixtures: shapes actually written by old app versions.
//    - Medication before v1.0.3 had no `alertSound` field at all.
//    - DoseLog optionals (`actualTime`, `snoozeUntil`) may be absent.
//    Dates use JSONEncoder's default deferred-to-date Double encoding,
//    exactly as the old StorageService wrote them.
struct LegacyDoseTime: Codable, Equatable {
    var id: UUID
    var hour: Int
    var minute: Int
    var doseAmount: Double
}

struct LegacyMedication: Codable, Equatable {
    var id: UUID
    var name: String
    var strength: String
    var form: String
    var themeColor: String
    var instruction: String
    var frequency: String
    var selectedDays: Set<Int>
    var doseTimes: [LegacyDoseTime]
    var intervalHours: Int?
    var currentStock: Double
    var refillThreshold: Double
    var refillAlertEnabled: Bool
    var notes: String
    var isActive: Bool
    var createdAt: Date
    var alertSound: String? // absent in files written before v1.0.3
}

struct LegacyDoseLog: Codable, Equatable {
    var id: UUID
    var medicationId: UUID
    var scheduledDate: Date
    var status: String
    var actualTime: Date?
    var doseAmount: Double
    var snoozeUntil: Date?
}

do {
    // createdAt 725760000 = seconds since 2001-01-01 (deferred-to-date).
    let medsFixture = """
    [{"id":"11111111-1111-1111-1111-111111111111","name":"Losartana","strength":"50 mg",\
    "form":"Tablet","themeColor":"Sapphire Blue","instruction":"Before meal",\
    "frequency":"Every day","selectedDays":[1,2,3,4,5,6,7],\
    "doseTimes":[{"id":"22222222-2222-2222-2222-222222222222","hour":8,"minute":0,"doseAmount":1}],\
    "intervalHours":8,"currentStock":42,"refillThreshold":5,"refillAlertEnabled":true,\
    "notes":"","isActive":true,"createdAt":725760000}]
    """
    let medsURL = root.appendingPathComponent("medications.json")
    try! Data(medsFixture.utf8).write(to: medsURL)
    let medStore = JSONFileStore<LegacyMedication>(directory: root, fileName: "medications.json")
    if case .loaded(let meds, let migrated) = medStore.load() {
        check(migrated && meds.count == 1, "pre-1.0.3 medications.json (no alertSound) loads as legacy")
        check(meds.first?.name == "Losartana" && meds.first?.currentStock == 42
              && meds.first?.doseTimes.first?.hour == 8 && meds.first?.alertSound == nil,
              "legacy medication fields survive migration intact")
        try! medStore.save(meds)
        if case .loaded(let again, let migratedAgain) = JSONFileStore<LegacyMedication>(
            directory: root, fileName: "medications.json").load() {
            check(again == meds && !migratedAgain, "migrated medications reload identically")
        } else {
            check(false, "migrated medications reload identically")
        }
    } else {
        check(false, "pre-1.0.3 medications.json loads as legacy")
    }

    let logsFixture = """
    [{"id":"33333333-3333-3333-3333-333333333333",\
    "medicationId":"11111111-1111-1111-1111-111111111111",\
    "scheduledDate":725846400,"status":"Taken","doseAmount":1}]
    """
    let logsURL = root.appendingPathComponent("dose_logs.json")
    try! Data(logsFixture.utf8).write(to: logsURL)
    let logStore = JSONFileStore<LegacyDoseLog>(directory: root, fileName: "dose_logs.json")
    if case .loaded(let logs, let migrated) = logStore.load() {
        check(migrated && logs.count == 1 && logs.first?.status == "Taken"
              && logs.first?.actualTime == nil && logs.first?.snoozeUntil == nil,
              "legacy dose_logs.json with absent optionals loads intact")
    } else {
        check(false, "legacy dose_logs.json with absent optionals loads intact")
    }
}

if failures > 0 {
    print("\(failures) test(s) failed")
    exit(1)
}
print("All JSONFileStore tests passed")
