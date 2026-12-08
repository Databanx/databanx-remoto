// Logs every FSEvents event under "/" whose path contains ".rustdesk_": time, event id, flags, path.
import CoreServices
import Foundation

let cb: FSEventStreamCallback = { _, _, n, paths, flags, ids in
    let arr = unsafeBitCast(paths, to: NSArray.self)
    for i in 0..<n {
        guard let p = arr[i] as? String, p.contains(".rustdesk_") else { continue }
        print(String(format: "%.3f id=%llu flags=0x%08x %@", Date().timeIntervalSince1970, ids[i], flags[i], p))
        fflush(stdout)
    }
}
let f = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes
let s = FSEventStreamCreate(nil, cb, nil, ["/"] as CFArray,
    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0, FSEventStreamCreateFlags(f))!
FSEventStreamSetDispatchQueue(s, DispatchQueue.main)
FSEventStreamStart(s)
print("evlog up")
fflush(stdout)
dispatchMain()
