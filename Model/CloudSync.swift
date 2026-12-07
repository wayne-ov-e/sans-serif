import CloudKit
import Foundation
import SwiftData
import SwiftUI

/// Keeps the lists in step with iCloud, and shares a list with other people.
///
/// The lists are stored on the device by SwiftData, which cannot share with
/// other people. So iCloud is spoken to here, through `CKSyncEngine`: every
/// list in a zone of its own (see `RecordCoder`). There are two engines. One
/// is for the user's own lists, in their private database. The other is for
/// lists other people shared with them, which iCloud keeps in a database of
/// its own.
///
/// Changes go out a moment after the store is saved. Changes made elsewhere
/// arrive by push, a few seconds after they are made, and are written into
/// the store, where the page sees them like any other change.
@MainActor
final class CloudSync {
    static let shared = CloudSync()

    private lazy var container = CKContainer(identifier: PageStore.cloudContainer)
    private var context: ModelContext?
    private var mine: CKSyncEngine?
    private var theirs: CKSyncEngine?
    private var observer: (any NSObjectProtocol)?
    private var listener: Listener?
    /// True while what iCloud sent is being written into the store. Those
    /// changes came from iCloud and are not sent back to it.
    private var isApplying = false
    /// The zone each task was last known to be in, to tell when one moves to another list.
    private var zoneOfTask: [UUID: CKRecordZone.ID] = [:]
    /// The zone of each list, kept for the moment a list is deleted.
    private var zoneOfList: [UUID: CKRecordZone.ID] = [:]

    /// Identities to treat as having a change waiting to be sent. The tests
    /// have no engine to ask, and say here what one would be holding.
    var heldBack: Set<CKRecord.ID> = []

    private static let nameKey = "cloudSync.myName"

    init() {}

    /// A sync with a store and no engines: what iCloud says can be written
    /// into the store, and nothing is sent. For the tests.
    init(storingIn context: ModelContext) {
        self.context = context
    }

    /// The user's name as iCloud gives it to people they share with. Known
    /// once a shared list has been opened.
    var myName: String? {
        get { UserDefaults.standard.string(forKey: Self.nameKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.nameKey) }
    }

    private static let typedNameKey = "cloudSync.myNameTyped"

    /// The user wrote their name themselves. iCloud's name for them does not replace it.
    private(set) var nameIsTyped: Bool {
        get { UserDefaults.standard.bool(forKey: Self.typedNameKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.typedNameKey) }
    }

    /// The name the user gives themselves on shared lists: it stands by the
    /// tasks they write and strike from now on. Blank, and iCloud's name for
    /// them is used again, when it gives one.
    func setName(_ typed: String) {
        let name = Self.tidied(typed)
        nameIsTyped = !name.isEmpty
        myName = name.isEmpty ? nil : name
    }

    /// A name as it is kept: on one line, without space round it, and not
    /// longer than fits beside a task.
    nonisolated static func tidied(_ name: String) -> String {
        let line = name.split(whereSeparator: \.isNewline).joined(separator: " ")
        return String(line.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
    }

    var isRunning: Bool { mine != nil }

    // MARK: Starting

    func start(context: ModelContext) {
        guard mine == nil else { return }
        self.context = context
        let delegate = Listener(owner: self)
        // The engines do not keep their delegate alive. Without this it is gone at once, and they say nothing.
        listener = delegate
        mine = CKSyncEngine(CKSyncEngine.Configuration(
            database: container.privateCloudDatabase, stateSerialization: Self.state(.private), delegate: delegate
        ))
        theirs = CKSyncEngine(CKSyncEngine.Configuration(
            database: container.sharedCloudDatabase, stateSerialization: Self.state(.shared), delegate: delegate
        ))
        // Said once the first fetch has come back. Only lists the app made on a
        // first launch are held meanwhile, and only new installs have those.
        heardFromICloud = UserDefaults.standard.bool(forKey: Self.heardKey)
        for list in lists() where !isHeld(list) {
            zoneOfList[list.id] = list.zoneID
            for task in list.tasks ?? [] { zoneOfTask[task.id] = list.zoneID }
        }
        // Whatever iCloud has never heard of goes out now: the first time, that is everything.
        for list in lists() where list.recordData == nil { queue(list, withTasks: true) }
        for task in tasks() where task.recordData == nil { queue(task) }
        // And what was changed or deleted while the iCloud sync line was struck.
        sendWhatWaited()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(
            forName: ModelContext.willSave, object: context, queue: .main
        ) { _ in
            MainActor.assumeIsolated { CloudSync.shared.storeWillSave() }
        }
    }

    // MARK: While sync is off

    private static let heardKey = "cloudSync.heard"
    private static let waitingChangedKey = "cloudSync.waiting.changed"
    private static let waitingZonesKey = "cloudSync.waiting.deletedZones"
    private static let waitingRecordsKey = "cloudSync.waiting.deletedRecords"

    /// The first fetch from iCloud has come back at least once. Until then the
    /// lists the app made on its first launch are held: see `settleSeeds`.
    var heardFromICloud = true

    /// The app is running with the iCloud sync line struck. Nothing is sent,
    /// but what is changed and deleted is noted, so that it can be sent when
    /// sync is back on. Before, such changes were never sent at all: the other
    /// devices kept the old words, the unstruck tasks and the deleted lists.
    func noteChangesWithoutSync(context: ModelContext) {
        guard mine == nil, observer == nil else { return }
        self.context = context
        rememberPlaces()
        observer = NotificationCenter.default.addObserver(
            forName: ModelContext.willSave, object: context, queue: .main
        ) { _ in
            MainActor.assumeIsolated { CloudSync.shared.storeWillSaveWithoutSync() }
        }
    }

    /// Where every list and task is kept in iCloud, as of now.
    func rememberPlaces() {
        for list in lists() {
            zoneOfList[list.id] = list.zoneID
            for task in list.tasks ?? [] { zoneOfTask[task.id] = list.zoneID }
        }
    }

    /// What `storeWillSave` would have handed the engine, written down instead.
    func storeWillSaveWithoutSync(defaults: UserDefaults = .standard) {
        guard mine == nil, !isApplying, let context else { return }
        var changed = Set(defaults.stringArray(forKey: Self.waitingChangedKey) ?? [])
        var zones = Set(defaults.stringArray(forKey: Self.waitingZonesKey) ?? [])
        var records = Set(defaults.stringArray(forKey: Self.waitingRecordsKey) ?? [])
        for model in context.deletedModelsArray {
            if let list = model as? TaskList {
                guard let zone = zoneOfList.removeValue(forKey: list.id) else { continue }
                // Only what iCloud has: a list it never heard of leaves nothing to delete.
                if list.recordData != nil { zones.insert(Self.written(zone)) }
                changed.remove(list.id.uuidString)
                for task in list.tasks ?? [] {
                    zoneOfTask[task.id] = nil
                    changed.remove(task.id.uuidString)
                }
            } else if let task = model as? TaskItem {
                changed.remove(task.id.uuidString)
                guard let zone = zoneOfTask.removeValue(forKey: task.id), zoneOfList.values.contains(zone) else { continue }
                if task.recordData != nil { records.insert(Self.written(task.id, in: zone)) }
            }
        }
        for model in context.insertedModelsArray + context.changedModelsArray {
            if let list = model as? TaskList {
                zoneOfList[list.id] = list.zoneID
                changed.insert(list.id.uuidString)
            } else if let task = model as? TaskItem, let zone = task.list?.zoneID {
                if let old = zoneOfTask[task.id], old != zone, task.recordData != nil {
                    // Moved to another list: its record in the old one is to go.
                    records.insert(Self.written(task.id, in: old))
                    task.recordData = nil
                }
                zoneOfTask[task.id] = zone
                changed.insert(task.id.uuidString)
            }
        }
        defaults.set(Array(changed), forKey: Self.waitingChangedKey)
        defaults.set(Array(zones), forKey: Self.waitingZonesKey)
        defaults.set(Array(records), forKey: Self.waitingRecordsKey)
    }

    /// What was noted while sync was off: the changes to send and the
    /// deletions to ask for, and forgets them.
    func takeWhatWaited(defaults: UserDefaults = .standard) -> (changed: [UUID], zones: [CKRecordZone.ID], records: [CKRecord.ID]) {
        let changed = (defaults.stringArray(forKey: Self.waitingChangedKey) ?? []).compactMap(UUID.init(uuidString:))
        let zones = (defaults.stringArray(forKey: Self.waitingZonesKey) ?? []).compactMap(Self.zone(written:))
        let records = (defaults.stringArray(forKey: Self.waitingRecordsKey) ?? []).compactMap(Self.record(written:))
        for key in [Self.waitingChangedKey, Self.waitingZonesKey, Self.waitingRecordsKey] { defaults.removeObject(forKey: key) }
        return (changed, zones, records)
    }

    private func sendWhatWaited() {
        let waited = takeWhatWaited()
        for zone in waited.zones { engine(for: zone)?.state.add(pendingDatabaseChanges: [.deleteZone(zone)]) }
        for record in waited.records { engine(for: record.zoneID)?.state.add(pendingRecordZoneChanges: [.deleteRecord(record)]) }
        // Only what was changed here: sending everything would write this
        // device's old copy over what other people changed meanwhile.
        for id in waited.changed {
            if let list = list(id) { queue(list, withTasks: false) } else if let task = task(id) { queue(task) }
        }
    }

    nonisolated static func written(_ zone: CKRecordZone.ID) -> String { "\(zone.zoneName)|\(zone.ownerName)" }

    nonisolated static func written(_ task: UUID, in zone: CKRecordZone.ID) -> String { "\(task.uuidString)|\(written(zone))" }

    nonisolated static func zone(written: String) -> CKRecordZone.ID? {
        let parts = written.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        return CKRecordZone.ID(zoneName: parts[0], ownerName: parts[1])
    }

    nonisolated static func record(written: String) -> CKRecord.ID? {
        let parts = written.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, UUID(uuidString: parts[0]) != nil, let zone = zone(written: parts[1]) else { return nil }
        return CKRecord.ID(recordName: parts[0], zoneID: zone)
    }

    // MARK: The first lists

    /// A list the app made on a first launch that waits for iCloud to be
    /// heard from before it is sent anywhere.
    func isHeld(_ list: TaskList) -> Bool {
        !heardFromICloud && list.isSeeded && list.recordData == nil
    }

    /// iCloud has been heard from for the first time on this device. The
    /// lists made on its first launch are settled: folded into the lists of
    /// the same name iCloud already had; removed if they are still as the app
    /// made them and iCloud has the user's lists (so that life, work and home
    /// renamed or deleted on another device do not come back with every new
    /// install); and otherwise sent like any other list.
    ///
    /// - Returns: the lists that are now to be sent.
    @discardableResult
    func settleSeeds() -> [TaskList] {
        heardFromICloud = true
        guard let context else { return [] }
        _ = try? context.mergeDuplicateDefaultLists()
        let all = lists()
        let iCloudHasLists = all.contains { $0.recordData != nil && !$0.isSomeoneElses }
        var kept: [TaskList] = []
        var count = all.count
        for seed in all where seed.isSeeded && seed.recordData == nil {
            let untouched = (seed.tasks ?? []).isEmpty && PageStore.defaultListNames.contains(seed.name)
            // The last list is never removed: there would be no page left.
            if iCloudHasLists, untouched, count > 1 {
                context.delete(seed)
                count -= 1
            } else {
                seed.isSeeded = false
                kept.append(seed)
            }
        }
        for list in kept { queue(list, withTasks: true) }
        try? context.save()
        return kept
    }

    /// Queues again whatever iCloud has still never taken: a save it refused
    /// is dropped by the engine, and would otherwise wait for the next launch.
    func catchUp() {
        guard mine != nil else { return }
        for list in lists() where list.recordData == nil { queue(list, withTasks: false) }
        for task in tasks() where task.recordData == nil { queue(task) }
    }

    private func engine(for zone: CKRecordZone.ID) -> CKSyncEngine? {
        zone.ownerName == CKCurrentUserDefaultName ? mine : theirs
    }

    private func lists() -> [TaskList] { (try? context?.fetch(FetchDescriptor<TaskList>())) ?? [] }
    private func tasks() -> [TaskItem] { (try? context?.fetch(FetchDescriptor<TaskItem>())) ?? [] }

    /// One list or task by its identity, asked of the store directly. Reading
    /// every task to find one made a large fetch from iCloud slower with the
    /// square of its size.
    private func list(_ id: UUID) -> TaskList? {
        var one = FetchDescriptor<TaskList>(predicate: #Predicate { $0.id == id })
        one.fetchLimit = 1
        return (try? context?.fetch(one))?.first
    }

    private func task(_ id: UUID) -> TaskItem? {
        var one = FetchDescriptor<TaskItem>(predicate: #Predicate { $0.id == id })
        one.fetchLimit = 1
        return (try? context?.fetch(one))?.first
    }

    // MARK: Keeping up

    /// Counts requests to send, so that only the latest goes ahead.
    private var sendRequests = 0
    private var watching: Task<Void, Never>?
    private var saving: Task<Void, Never>?
    /// Every send and every fetch the app asks of the engines goes through
    /// here, one at a time. An engine stops the app if it is asked to send
    /// while it is already sending for the app: build 21, which saved and so
    /// sent several times a second, stopped at every launch that way.
    private let turn = OneAtATime()
    /// How long a change may wait to be saved. Nothing is sent until the store
    /// is saved, and left to itself the store saves when it finds a moment,
    /// which can be many seconds.
    static let saveInterval: Duration = .milliseconds(150)

    /// How often iCloud is asked for changes while the app is open. Changes
    /// are pushed to the app as well, but a push can take many seconds, and
    /// the system holds pushes back when there are many. With a shared list,
    /// someone else may be writing on it right now.
    static let watchInterval: (shared: Duration, alone: Duration) = (.seconds(1), .seconds(20))

    /// Sends what is waiting, now. Left to itself the engine sends when the
    /// system finds a good moment, which can be several seconds away.
    private func sendSoon() {
        guard mine != nil else { return }
        // The latest request is the one that sends. An earlier one still
        // waiting gives way to it. One already sending is left to finish:
        // stopping it part way made iCloud drop everything it carried.
        sendRequests += 1
        let request = sendRequests
        // Detached: a save can happen while an engine is telling the app of
        // changes, and work started there must not carry the engine's own
        // context with it into a call back to the engine.
        Task.detached { [weak self] in
            // A moment, so that a run of changes goes out together.
            try? await Task.sleep(for: .milliseconds(100))
            await self?.sendWaiting(for: request)
        }
    }

    /// Sends what each engine has waiting, when it is this send's turn.
    private func sendWaiting(for request: Int) async {
        guard request == sendRequests else { return }
        await turn.run {
            for engine in [self.mine, self.theirs].compactMap({ $0 }) {
                let state = engine.state
                guard !state.pendingRecordZoneChanges.isEmpty || !state.pendingDatabaseChanges.isEmpty
                else { continue }
                try? await engine.sendChanges()
            }
        }
        // Changes made while that was going out have had their own request
        // give way to it, or are still waiting their moment: none is left behind.
    }

    /// While the app is open, iCloud is asked for changes every few seconds,
    /// so that what someone else writes on a shared list shows up as they
    /// write it. Stopped when the app steps back.
    func watch(_ isOpen: Bool) {
        watching?.cancel()
        watching = nil
        saving?.cancel()
        saving = nil
        guard isOpen, mine != nil else { return }
        saving = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.saveInterval)
                guard let self, let context = self.context else { return }
                // Saving is what queues a change and sends it. See `storeWillSave`.
                if !self.isApplying, context.hasChanges { try? context.save() }
            }
        }
        watching = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // A list shared by the user is in their own part of iCloud, and
                // one shared with them is in the other: both are asked.
                await self.turn.run {
                    try? await self.theirs?.fetchChanges()
                    try? await self.mine?.fetchChanges()
                }
                let interval = self.lists().contains(where: \.isShared)
                    ? Self.watchInterval.shared : Self.watchInterval.alone
                try? await Task.sleep(for: interval)
            }
        }
    }

    // MARK: What changed here

    /// The store is about to be saved: everything added, changed or removed since the last save is queued.
    private func storeWillSave() {
        guard !isApplying, let context else { return }
        for model in context.deletedModelsArray {
            if let list = model as? TaskList {
                guard let zone = zoneOfList.removeValue(forKey: list.id) else { continue }
                // The whole zone goes. For a list someone else shared, that is leaving it.
                engine(for: zone)?.state.add(pendingDatabaseChanges: [.deleteZone(zone)])
                for task in list.tasks ?? [] { zoneOfTask[task.id] = nil }
            } else if let task = model as? TaskItem {
                guard let zone = zoneOfTask.removeValue(forKey: task.id), zoneOfList.values.contains(zone) else { continue }
                engine(for: zone)?.state.add(pendingRecordZoneChanges: [
                    .deleteRecord(CKRecord.ID(recordName: task.id.uuidString, zoneID: zone)),
                ])
            }
        }
        for model in context.insertedModelsArray + context.changedModelsArray {
            if let list = model as? TaskList {
                queue(list, withTasks: false)
            } else if let task = model as? TaskItem {
                queue(task)
            }
        }
        sendSoon()
    }

    private func queue(_ list: TaskList, withTasks: Bool) {
        guard !isHeld(list) else { return }
        let zone = list.zoneID
        if zoneOfList[list.id] == nil || list.recordData == nil, !list.isSomeoneElses {
            mine?.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zone))])
        }
        zoneOfList[list.id] = zone
        engine(for: zone)?.state.add(pendingRecordZoneChanges: [.saveRecord(list.recordID)])
        if withTasks { for task in list.tasks ?? [] { queue(task) } }
    }

    private func queue(_ task: TaskItem) {
        guard let list = task.list, !isHeld(list) else { return }
        let zone = list.zoneID
        if let old = zoneOfTask[task.id], old != zone {
            // Moved to another list: it leaves the old zone and is written afresh in the new one.
            engine(for: old)?.state.add(pendingRecordZoneChanges: [
                .deleteRecord(CKRecord.ID(recordName: task.id.uuidString, zoneID: old)),
            ])
            task.recordData = nil
        }
        zoneOfTask[task.id] = zone
        engine(for: zone)?.state.add(pendingRecordZoneChanges: [
            .saveRecord(CKRecord.ID(recordName: task.id.uuidString, zoneID: zone)),
        ])
    }

    // MARK: Sending

    /// The record to send for an identity iCloud is waiting on, or nothing if it is gone.
    func record(for id: CKRecord.ID) -> CKRecord? {
        guard let uuid = UUID(uuidString: id.recordName) else { return nil }
        if let list = list(uuid), list.zoneID == id.zoneID {
            let record = RecordCoder.record(type: RecordCoder.listType, id: id, systemFields: list.recordData)
            RecordCoder.write(list.fields, to: record)
            return record
        }
        if let task = task(uuid), task.list?.zoneID == id.zoneID {
            let record = RecordCoder.record(type: RecordCoder.taskType, id: id, systemFields: task.recordData)
            RecordCoder.write(task.fields, to: record)
            return record
        }
        return nil
    }

    // MARK: What iCloud says

    fileprivate func handle(_ event: CKSyncEngine.Event, from engine: CKSyncEngine) {
        #if DEBUG
        Self.log(event, mine: engine === mine)
        #endif
        switch event {
        case .stateUpdate(let update):
            Self.keep(update.stateSerialization, engine === mine ? .private : .shared)
        case .fetchedDatabaseChanges(let changes):
            applying {
                for deletion in changes.deletions { removeList(in: deletion.zoneID) }
            }
        case .fetchedRecordZoneChanges(let changes):
            // What someone else wrote takes its place on the page the way a
            // line written here does: the others make room for it.
            withAnimation(changes.modifications.isEmpty && changes.deletions.isEmpty ? nil : .shuffle) {
              applying {
                // Lists before tasks, so that a task finds its list.
                let records = changes.modifications.map(\.record)
                for record in records where record.recordType == RecordCoder.listType { take(list: record) }
                for record in records where record.recordType == RecordCoder.taskType { take(task: record) }
                for record in records { if let share = record as? CKShare { take(share: share) } }
                for deletion in changes.deletions {
                    remove(deletion.recordID, type: deletion.recordType)
                    if deletion.recordType == CKRecord.SystemType.share { shareGone(in: deletion.recordID.zoneID) }
                }
              }
            }
            // Two devices each made life, work and home before they met. Folding
            // them together is a change of ours, and goes out like any other.
            _ = try? context?.mergeDuplicateDefaultLists()
            // And a repeat is left with one copy still to be done, no more and no fewer.
            _ = context?.tidyRepeats()
            try? context?.save()
        case .sentRecordZoneChanges(let sent):
            applying {
                for record in sent.savedRecords { rememberSystemFields(of: record) }
                for failure in sent.failedRecordSaves { resolve(failure, in: engine) }
            }
            // A deletion that went down with a batch iCloud refused is asked
            // for again. The task is already gone from this store, so nothing
            // else would ever ask: it would stay in iCloud and on everyone
            // else's page, and come back here the next time it was changed.
            for (id, error) in sent.failedRecordDeletes where Self.deletesAgain(after: error.code) {
                engine.state.add(pendingRecordZoneChanges: [.deleteRecord(id)])
            }
        case .didFetchChanges:
            // The first word from iCloud on this device: the first lists are settled.
            if engine === mine, !heardFromICloud {
                UserDefaults.standard.set(true, forKey: Self.heardKey)
                settleSeeds()
                sendSoon()
            }
        case .accountChange(let change):
            if case .signIn = change.changeType { return }
            // Signed out, or another account: what iCloud knew of these lists no longer holds.
            applying { forgetAccount() }
        default:
            break
        }
    }

    /// Runs changes that come from iCloud, saved without being sent back to it.
    func applying(_ changes: () -> Void) {
        // What the user changed and the store has not saved yet is theirs, and
        // is saved first, so that it is sent and not taken for iCloud's.
        try? context?.save()
        isApplying = true
        // What iCloud sends is not the user's to undo, and undo never sees
        // anything of it that is not saved.
        let undo = context?.undoManager
        undo?.disableUndoRegistration()
        changes()
        try? context?.save()
        undo?.enableUndoRegistration()
        isApplying = false
    }

    /// A save found no zone to go in. If iCloud once had the list, or says
    /// the user deleted the zone, the list was deleted somewhere else.
    nonisolated static func wasDeletedElsewhere(code: CKError.Code, iCloudHadList: Bool) -> Bool {
        code == .userDeletedZone || iCloudHadList
    }

    /// A deletion iCloud did not carry out is sent again after these. After
    /// "no such record" or "no such zone" there is nothing left to delete.
    nonisolated static func deletesAgain(after code: CKError.Code) -> Bool {
        switch code {
        case .batchRequestFailed, .operationCancelled, .serverRecordChanged: true
        default: false
        }
    }

    /// One of the user's own lists is shared: said by the share itself, which
    /// reaches every device of theirs. The list record does not say it, so
    /// without this a list shared from the phone was not known to be shared
    /// on the iPad: no names by its tasks there, and iCloud asked rarely.
    func take(share: CKShare) {
        let zone = share.recordID.zoneID
        guard zone.ownerName == CKCurrentUserDefaultName,
              let id = RecordCoder.listID(fromZone: zone.zoneName), let list = list(id)
        else { return }
        if !list.isShared { list.isShared = true }
        let link = share.url?.absoluteString
        if list.shareURL != link { list.shareURL = link }
    }

    /// The share of one of the user's own lists was taken down, on another device.
    func shareGone(in zone: CKRecordZone.ID) {
        guard zone.ownerName == CKCurrentUserDefaultName,
              let id = RecordCoder.listID(fromZone: zone.zoneName), let list = list(id)
        else { return }
        sharingStopped(for: list)
    }

    /// The iCloud account is gone or has changed. Nothing iCloud said of
    /// these lists holds any longer: lists other people shared were shared
    /// with the old account and leave with it, the user's own are no longer
    /// shared with anyone, and iCloud's name for the user is asked for again.
    func forgetAccount() {
        for list in lists() {
            if list.isSomeoneElses {
                removeList(in: list.zoneID)
            } else {
                list.recordData = nil
                if list.isShared { list.isShared = false }
                if list.shareURL != nil { list.shareURL = nil }
            }
        }
        for task in tasks() { task.recordData = nil }
        zoneOfList = [:]
        zoneOfTask = [:]
        for list in lists() {
            zoneOfList[list.id] = list.zoneID
            for task in list.tasks ?? [] { zoneOfTask[task.id] = list.zoneID }
        }
        if !nameIsTyped { myName = nil }
    }

    func take(list record: CKRecord) {
        guard let context, let id = UUID(uuidString: record.recordID.recordName) else { return }
        let zone = record.recordID.zoneID
        let list = list(id) ?? {
            let new = TaskList(name: "", order: 0)
            new.id = id
            context.insert(new)
            return new
        }()
        // A change made here and not yet sent is newer than anything iCloud
        // can be sending back, which may only be the echo of an earlier save.
        // It stands, and goes out on top of what iCloud has.
        if !isWaitingToSend(record.recordID) { list.fields = RecordCoder.listFields(of: record) }
        list.recordData = RecordCoder.systemFields(of: record)
        if zone.ownerName != CKCurrentUserDefaultName {
            list.zoneOwner = zone.ownerName
            list.isShared = true
        }
        zoneOfList[id] = zone
    }

    func take(task record: CKRecord) {
        guard let context, let id = UUID(uuidString: record.recordID.recordName),
              let listID = RecordCoder.listID(fromZone: record.recordID.zoneID.zoneName)
        else { return }
        let zone = record.recordID.zoneID
        // A task can arrive before its list. The list is made now and named when its own record comes.
        let list = self.list(listID) ?? {
            let new = TaskList(name: "", order: Double(lists().count))
            new.id = listID
            if zone.ownerName != CKCurrentUserDefaultName {
                new.zoneOwner = zone.ownerName
                new.isShared = true
            }
            context.insert(new)
            zoneOfList[listID] = zone
            return new
        }()
        let fields = RecordCoder.taskFields(of: record)
        let task = self.task(id) ?? {
            let new = TaskItem(text: fields.text, order: fields.order, list: list)
            new.id = id
            context.insert(new)
            return new
        }()
        // As for lists: a strike made a moment ago must not be undone by the
        // echo of the save before it (build 18 lost strikes this way).
        if !isWaitingToSend(record.recordID) { task.fields = fields }
        if task.list !== list { task.list = list }
        task.recordData = RecordCoder.systemFields(of: record)
        zoneOfTask[id] = zone
    }

    /// A change to this record is queued and has not gone out yet.
    private func isWaitingToSend(_ id: CKRecord.ID) -> Bool {
        if heldBack.contains(id) { return true }
        guard let engine = engine(for: id.zoneID) else { return false }
        return engine.state.pendingRecordZoneChanges.contains { change in
            if case .saveRecord(let waiting) = change { return waiting == id }
            return false
        }
    }

    func remove(_ id: CKRecord.ID, type: CKRecord.RecordType) {
        guard let context, let uuid = UUID(uuidString: id.recordName) else { return }
        if type == RecordCoder.taskType, let task = task(uuid),
           task.list?.zoneID == id.zoneID {
            zoneOfTask[uuid] = nil
            if task.isLive, let series = task.series { context.repeatEndedElsewhere(series, besides: task) }
            context.delete(task)
        }
    }

    func removeList(in zone: CKRecordZone.ID) {
        guard let context, let id = RecordCoder.listID(fromZone: zone.zoneName),
              let list = list(id), list.zoneID == zone
        else { return }
        // The last list is never removed: there would be no page left.
        guard lists().count > 1 else {
            list.recordData = nil
            list.zoneOwner = nil
            list.isShared = false
            return
        }
        zoneOfList[id] = nil
        for task in list.tasks ?? [] { zoneOfTask[task.id] = nil }
        context.delete(list)
    }

    func rememberSystemFields(of record: CKRecord) {
        guard let id = UUID(uuidString: record.recordID.recordName) else { return }
        let data = RecordCoder.systemFields(of: record)
        if record.recordType == RecordCoder.listType {
            list(id)?.recordData = data
        } else {
            task(id)?.recordData = data
        }
    }

    /// A change that iCloud would not take.
    private func resolve(_ failure: CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave, in engine: CKSyncEngine) {
        let id = failure.record.recordID
        switch failure.error.code {
        case .serverRecordChanged:
            // iCloud has a newer copy than the one this change was made on. Most
            // often that is our own earlier save, still on its way when this one
            // was made. What iCloud has is noted, and the change is sent again on
            // top of it: the last change to reach iCloud wins.
            guard let server = failure.error.serverRecord else { return }
            rememberSystemFields(of: server)
            engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
        case .zoneNotFound, .userDeletedZone:
            guard id.zoneID.ownerName == CKCurrentUserDefaultName else { break }
            let held = RecordCoder.listID(fromZone: id.zoneID.zoneName).flatMap { list($0) }
            if Self.wasDeletedElsewhere(code: failure.error.code, iCloudHadList: held?.recordData != nil) {
                // iCloud had this list and its zone is gone: it was deleted on
                // another device. It goes here too. Making the zone again for
                // this one record brought half the list back, without its name.
                removeList(in: id.zoneID)
            } else {
                // Never sent yet: the zone has to exist before anything can be
                // written in it, and the whole list goes with it.
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: id.zoneID))])
                if let held { queue(held, withTasks: true) } else { engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)]) }
            }
        case .unknownItem:
            // iCloud no longer has the record this was a change to. It is written afresh.
            if let uuid = UUID(uuidString: id.recordName) {
                list(uuid)?.recordData = nil
                task(uuid)?.recordData = nil
            }
            engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
        case .batchRequestFailed, .operationCancelled:
            // Nothing wrong with this change: it was sent together with one that
            // iCloud refused, and went down with it. It is sent again. Left
            // alone it would wait until the task was next changed, which on a
            // shared list reads as the other person never getting it.
            engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
        default:
            // The network, a busy server, a full account: the engine tries again by itself.
            break
        }
    }

    #if DEBUG
    /// What the engines are doing, in the console of a development build.
    private static func log(_ event: CKSyncEngine.Event, mine: Bool) {
        let side = mine ? "private" : "shared"
        switch event {
        case .accountChange(let change): NSLog("SYNC \(side): account \(String(describing: change.changeType))")
        case .fetchedDatabaseChanges(let changes):
            NSLog("SYNC \(side): zones changed \(changes.modifications.count), deleted \(changes.deletions.count)")
        case .fetchedRecordZoneChanges(let changes):
            NSLog("SYNC \(side): fetched \(changes.modifications.count) records, \(changes.deletions.count) deletions")
        case .sentDatabaseChanges(let sent):
            NSLog("SYNC \(side): zones saved \(sent.savedZones.count), failed \(sent.failedZoneSaves.map { $0.error.code.rawValue })")
        case .sentRecordZoneChanges(let sent):
            NSLog("SYNC \(side): records saved \(sent.savedRecords.count), failed \(sent.failedRecordSaves.map { $0.error.code.rawValue }), deleted \(sent.deletedRecordIDs.count)")
        case .didFetchRecordZoneChanges(let done):
            if let error = done.error { NSLog("SYNC \(side): fetch of \(done.zoneID.zoneName) failed \(error.code.rawValue)") }
        default: break
        }
    }
    #endif

    // MARK: The engines' memory

    private enum Side: String { case `private`, shared }

    private static func state(_ side: Side) -> CKSyncEngine.State.Serialization? {
        guard let data = UserDefaults.standard.data(forKey: "cloudSync.state.\(side.rawValue)") else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    private static func keep(_ state: CKSyncEngine.State.Serialization, _ side: Side) {
        UserDefaults.standard.set(try? JSONEncoder().encode(state), forKey: "cloudSync.state.\(side.rawValue)")
    }

    // MARK: Sharing

    /// The share for a list, made if it has none yet. The list's zone is
    /// shared, so its tasks and its archive go with it and nothing else does.
    /// Anyone who is given the link can join, and read and write the list.
    func share(for list: TaskList) async throws -> CKShare {
        guard let mine, !list.isSomeoneElses else { throw CKError(.permissionFailure) }
        // The list should be in iCloud before it is shared. If sending stumbles
        // on something else that is waiting, that is not a reason to give up:
        // what sharing itself needs is the list's zone, which is made sure of here.
        catchUp()
        await turn.run { try? await mine.sendChanges() }
        let zone = list.zoneID
        let database = container.privateCloudDatabase
        _ = try? await database.save(CKRecordZone(zoneID: zone))
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone)
        var share: CKShare
        if let existing = try? await database.record(for: shareID) as? CKShare {
            share = existing
        } else {
            share = CKShare(recordZoneID: zone)
        }
        // The link is the invitation. A share made by an earlier build let
        // nobody in by the link alone, and is opened up here.
        // And it goes out dressed: the list's name, and the card drawn for it.
        let dressed = dress(share, for: list)
        if share.publicPermission != .readWrite || share.url == nil || dressed {
            share.publicPermission = .readWrite
            guard let saved = try await database.save(share) as? CKShare else { throw CKError(.internalError) }
            share = saved
        }
        list.isShared = true
        list.shareURL = share.url?.absoluteString
        noteName(from: share)
        return share
    }

    /// The share of a list as it stands, without making one: nothing for a
    /// list of the user's own that has never been shared.
    func currentShare(for list: TaskList) async throws -> CKShare? {
        if list.isSomeoneElses { return try await joinedShare(for: list) }
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: list.zoneID)
        do {
            var share = try await container.privateCloudDatabase.record(for: shareID) as? CKShare
            if let found = share {
                noteName(from: found)
                // A list renamed since it was shared, or shared by an earlier
                // build without its card: the link is brought up to date. If
                // that cannot be saved just now, the share is still the share.
                if dress(found, for: list),
                   let saved = try? await container.privateCloudDatabase.save(found) as? CKShare {
                    share = saved
                }
            }
            return share
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            return nil
        }
    }

    /// Takes someone off a list the user shared. With the link they can come back.
    func remove(_ person: SharePerson, from list: TaskList) async throws -> CKShare? {
        guard !list.isSomeoneElses, let share = try await currentShare(for: list) else { return nil }
        guard let participant = share.participants.first(where: { SharePerson.identity(of: $0) == person.id }),
              participant.role != .owner
        else { return share }
        share.removeParticipant(participant)
        return try await container.privateCloudDatabase.save(share) as? CKShare
    }

    /// Gives a share what is shown with its link, in Messages and wherever
    /// else it is sent, and to the person invited before they join: the
    /// list's name and the card drawn for it. Only the name: nothing written
    /// on the list is shown to someone who has not joined.
    ///
    /// - Returns: whether anything was changed, and so is to be saved.
    @discardableResult
    func dress(_ share: CKShare, for list: TaskList) -> Bool {
        let title = share[CKShare.SystemFieldKey.title] as? String
        let hasCard = share[CKShare.SystemFieldKey.thumbnailImageData] as? Data != nil
        guard title != list.name || !hasCard else { return false }
        share[CKShare.SystemFieldKey.title] = list.name
        share[CKShare.SystemFieldKey.thumbnailImageData] = ShareCard.png(named: list.name)
        return true
    }

    /// The list is the user's alone again: the share is taken down, and the link stops working.
    func stopSharing(_ list: TaskList) async throws {
        guard !list.isSomeoneElses else { throw CKError(.permissionFailure) }
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: list.zoneID)
        do {
            try await container.privateCloudDatabase.deleteRecord(withID: shareID)
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            // Already gone.
        }
        sharingStopped(for: list)
    }

    /// The share of a list someone else shared, to see who is on it or to leave.
    func joinedShare(for list: TaskList) async throws -> CKShare {
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: list.zoneID)
        guard let share = try await container.sharedCloudDatabase.record(for: shareID) as? CKShare else {
            throw CKError(.unknownItem)
        }
        noteName(from: share)
        return share
    }

    var cloudContainer: CKContainer { container }

    /// An invitation was opened: the list is joined and fetched.
    func accept(_ metadata: CKShare.Metadata) async {
        // With the iCloud sync line struck there is nothing to fetch the list
        // with: it would be joined in iCloud and never appear. The page says so.
        guard isRunning else {
            Self.say("Turn on iCloud sync to join a shared list.")
            return
        }
        do {
            let share = try await container.accept(metadata)
            noteName(from: share)
            await turn.run { try? await self.theirs?.fetchChanges() }
        } catch {
            // The invitation was withdrawn, or there is no network. Nothing is joined.
            Self.say("Could not join the list just now.")
        }
    }

    /// Something for the page to say where the list names are, for a moment.
    static let said = Notification.Name("app.sans-serif.said")

    static func say(_ words: String) {
        NotificationCenter.default.post(name: said, object: words)
    }

    /// The list is no longer shared with anyone: sharing was stopped from the share sheet.
    func sharingStopped(for list: TaskList) {
        list.isShared = false
        list.shareURL = nil
    }

    /// Asks iCloud what it calls the user, before any list is shared, so the
    /// name is there to begin with and only changed by those who want another
    /// (Wayne, Nov 19, 2026). Nothing is asked once a name is known or written.
    func learnName() async {
        guard isRunning, !nameIsTyped, myName?.isEmpty != false else { return }
        guard let id = try? await container.userRecordID(),
              let me = try? await container.shareParticipant(forUserRecordID: id)
        else { return }
        noteName(me.userIdentity.nameComponents)
    }

    private func noteName(from share: CKShare) {
        noteName(share.currentUserParticipant?.userIdentity.nameComponents)
    }

    private func noteName(_ components: PersonNameComponents?) {
        guard let components else { return }
        let name = PersonNameComponentsFormatter.localizedString(from: components, style: .short)
        // What the user wrote themselves stands.
        if !name.isEmpty, !nameIsTyped { myName = name }
    }
}

/// The engines speak on threads of their own. This hears them and passes what
/// they say to the main actor, where the store lives.
private final class Listener: CKSyncEngineDelegate {
    private unowned let owner: CloudSync

    init(owner: CloudSync) {
        self.owner = owner
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        await owner.handle(event, from: syncEngine)
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let scope = context.options.scope
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        let owner = owner
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { id in
            if let record = await owner.record(for: id) { return record }
            // Gone since it was queued: nothing to send.
            syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(id)])
            return nil
        }
    }
}

/// Someone on a shared list, as the share screen names them.
struct SharePerson: Identifiable, Equatable {
    let id: String
    var name: String
    var isOwner: Bool
    var isMe: Bool
    /// Invited, and has not opened the list yet.
    var isWaiting: Bool

    /// What tells one person on a share from another.
    static func identity(of participant: CKShare.Participant) -> String {
        participant.userIdentity.userRecordID?.recordName
            ?? participant.userIdentity.lookupInfo?.emailAddress
            ?? participant.userIdentity.lookupInfo?.phoneNumber
            ?? "unknown"
    }

    /// The name to show for a person iCloud describes this way. iCloud only
    /// gives a name for people who let themselves be found by it.
    static func name(components: PersonNameComponents?, email: String?, phone: String?) -> String {
        if let components {
            let name = PersonNameComponentsFormatter.localizedString(from: components, style: .default)
            if !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        }
        if let email, !email.isEmpty { return email }
        if let phone, !phone.isEmpty { return phone }
        return "Someone"
    }

    /// Everyone on a share: the owner first, then the rest by name.
    /// `myName` is what the user calls themselves, shown for them in place of iCloud's name.
    static func people(on share: CKShare, myName: String? = nil) -> [SharePerson] {
        let me = share.currentUserParticipant.map(identity)
        return share.participants.map { participant in
            SharePerson(
                id: identity(of: participant),
                name: identity(of: participant) == me && myName?.isEmpty == false ? myName ?? "" : name(
                    components: participant.userIdentity.nameComponents,
                    email: participant.userIdentity.lookupInfo?.emailAddress,
                    phone: participant.userIdentity.lookupInfo?.phoneNumber
                ),
                isOwner: participant.role == .owner,
                isMe: identity(of: participant) == me,
                isWaiting: participant.acceptanceStatus != .accepted
            )
        }
        .sorted(by: before)
    }

    static func before(_ one: SharePerson, _ other: SharePerson) -> Bool {
        if one.isOwner != other.isOwner { return one.isOwner }
        return one.name.localizedCaseInsensitiveCompare(other.name) == .orderedAscending
    }

    /// What stands after the name: who they are to the list.
    var note: String? {
        switch (isMe, isOwner, isWaiting) {
        case (true, true, _): "you, owner"
        case (true, false, _): "you"
        case (false, true, _): "owner"
        case (false, false, true): "invited"
        default: nil
        }
    }
}

/// Lets one piece of work through at a time, in the order it was asked for.
@MainActor
final class OneAtATime {
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func run<Result>(_ work: () async -> Result) async -> Result {
        if isBusy {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            isBusy = true
        }
        // The turn is handed straight to whoever is next, or given up.
        defer {
            if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
        }
        return await work()
    }
}
