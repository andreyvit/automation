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
    PagerNotification.process(info, store: store, now: { now })
}

var loud = try fixture("loud")
let id = loud["pageId"] as! String
loud["wakeUntil"] = now.timeIntervalSince1970 + 90
if args[3] == "cancel" {
    precondition(rings(loud))
    let cancel = try fixture("cancel")
    precondition(!rings(cancel) && store.isStopped(id))
    precondition(!rings(loud))
    exit(0)
}

precondition(!rings(loud))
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
precondition(!PagerNotification.process(loud, store: unavailable, now: { now }))
precondition(rings(loud)) // A transient read failure must not persist a stop.
var aps = loud["aps"] as! [String: Any]
aps["mutable-content"] = nil
loud["aps"] = aps
precondition(!rings(loud))

if let offset = Int(args[3]) {
    for i in offset..<(offset + 16) {
        precondition(store.stop(String(format: "%032x", i)))
    }
    exit(0)
}
for i in 0..<32 { precondition(store.isStopped(String(format: "%032x", i))) }
precondition(store.status(id) == .stopped && store.status(other) == .active)
precondition(!store.stop("../invalid") && store.isStopped("../invalid"))
for url in [nil, directory.appendingPathComponent("missing")] {
    let failed = PagerStopStore.Markers(directory: url)
    precondition(failed.status(other) == .unknown)
    precondition(failed.isStopped(other) && !failed.stop(other))
}
precondition(store.status(other) == .active)
print("Pager stop and notification tests passed")
