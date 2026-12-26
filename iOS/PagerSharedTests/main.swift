import Foundation

let args = CommandLine.arguments
let directory = URL(fileURLWithPath: args[2])
let store = PagerStopStore.Markers(directory: directory)
func fixture(_ name: String) throws -> [String: Any] {
    let url = URL(fileURLWithPath: args[1]).appendingPathComponent(name + ".json")
    return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
}

let now = Date(timeIntervalSince1970: 2_000_000_000)
func rings(_ info: [String: Any]) -> Bool {
    var result: Bool?
    PagerNotification.process(info, store: store, now: { now }, cancelAlarm: { _ in }) {
        precondition(result == nil)
        result = $0
    }
    return result!
}

var loud = try fixture("loud")
let id = loud["pageId"] as! String
loud["wakeUntil"] = now.timeIntervalSince1970 + 90
if args[3] == "cancel" {
    precondition(rings(loud))
    let cancel = try fixture("cancel")
    var canceled: UUID?
    PagerNotification.process(cancel, store: store, cancelAlarm: { uuid in
        precondition(store.contains(.cancel, id))
        canceled = uuid
    }, deliver: { precondition(!$0) })
    precondition(canceled == PagerStopStore.alarmID(id) && store.pendingIDs().isEmpty)
    let ack = String(repeating: "d", count: 32)
    precondition(store.write(.ack, ack))
    // A crash after the first atomic write must leave both a stop and an ack.
    let filename = "pager-ack-" + PagerStopStore.alarmID(ack)!.uuidString
    try FileManager.default.removeItem(at: directory.appendingPathComponent(filename))
    precondition(!rings(loud))
    exit(0)
}

precondition(!rings(loud))
if let offset = Int(args[3]) {
    for i in offset..<(offset + 16) {
        precondition(store.stop(String(format: "%032x", i)))
    }
    exit(0)
}
let other = String(repeating: "b", count: 32)
loud["pageId"] = other
loud["wakeId"] = other
precondition(rings(loud))
loud["pageId"] = nil
precondition(rings(loud))
for key in ["gentle", "cancel", "w"] {
    let info = try fixture(key)
    precondition(!rings(info))
}
for seconds in [0, -1, 902, 901] {
    loud["wakeUntil"] = now.timeIntervalSince1970 + Double(seconds)
    precondition(rings(loud) == (seconds == 901))
}
let unavailable = PagerStopStore.Markers(directory: nil)
PagerNotification.process(loud, store: unavailable, now: { now }, cancelAlarm: { _ in fatalError() }) {
    precondition(!$0)
}
precondition(rings(loud)) // A transient read failure must not persist a stop.
var raced = loud
let racingID = String(repeating: "a", count: 31) + "4"
raced["wakeId"] = racingID
PagerNotification.process(raced, store: store, now: {
    precondition(store.status(racingID) == .active)
    precondition(store.stop(racingID))
    return now
}, cancelAlarm: { _ in fatalError() }, deliver: { precondition(!$0) })
precondition(store.status(racingID) == .stopped)
var aps = loud["aps"] as! [String: Any]
aps["mutable-content"] = nil
loud["aps"] = aps
precondition(!rings(loud))

for i in 0..<32 { precondition(store.isStopped(String(format: "%032x", i))) }
precondition(store.status(id) == .stopped && store.status(other) == .active)
precondition(!store.stop("../invalid") && store.isStopped("../invalid"))
for url in [nil, directory.appendingPathComponent("missing")] {
    let failed = PagerStopStore.Markers(directory: url)
    precondition(failed.status(other) == .unknown)
    precondition(failed.isStopped(other) && !failed.stop(other))
}
precondition(store.status(other) == .active)
let ack = String(repeating: "d", count: 32)
precondition(store.isStopped(ack) && !store.contains(.cancel, ack))
precondition(store.stoppedIDs().contains(id) && store.stoppedIDs().contains(ack))
precondition(store.pendingIDs() == [ack])
precondition(store.stop(ack) && store.pendingIDs() == [ack])
precondition(store.write(.sent, ack) && store.pendingIDs().isEmpty && store.isStopped(ack))
let lock = open(directory.path, O_RDONLY | O_DIRECTORY)
precondition(flock(lock, LOCK_EX | LOCK_NB) == 0)
store.handoff(other) { precondition(!$0) }
close(lock)
store.handoff(other) { audible in
    precondition(audible)
    let contender = open(directory.path, O_RDONLY | O_DIRECTORY)
    precondition(flock(contender, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK)
    close(contender)
}
let suspended = String(repeating: "e", count: 32)
store.handoff(other) { audible in
    precondition(audible)
    // A suspended reader cannot block persistence forever.
    precondition(store.stop(suspended))
}
precondition(store.isStopped(suspended))
let failedPrimary = String(repeating: "f", count: 32)
precondition(chmod(directory.path, 0o500) == 0)
precondition(store.write(.ack, failedPrimary))
precondition(chmod(directory.path, 0o700) == 0)
precondition(store.status(failedPrimary) == .stopped && store.pendingIDs() == [failedPrimary])
print("Pager stop and notification tests passed")
