// Prints every FSEvents path under "/" that contains ".rdprobe_", for the given number of seconds.
import CoreServices
import Foundation

let cb: FSEventStreamCallback = { _, _, n, paths, _, _ in
    let arr = unsafeBitCast(paths, to: NSArray.self)
    for i in 0..<n {
        if let p = arr[i] as? String, p.contains(".rdprobe_") {
            print("saw \(p)")
            fflush(stdout)
        }
    }
}
let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes
let s = FSEventStreamCreate(nil, cb, nil, ["/"] as CFArray,
    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0, FSEventStreamCreateFlags(flags))!
FSEventStreamSetDispatchQueue(s, DispatchQueue.main)
FSEventStreamStart(s)
print("watching as uid \(getuid())")
fflush(stdout)
DispatchQueue.main.asyncAfter(deadline: .now() + Double(CommandLine.arguments[1])!) { exit(0) }
dispatchMain()
