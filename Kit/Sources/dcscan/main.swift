import DiskCleanerKit
import Foundation

// Debugging aid: scan a folder from the command line and print the largest items.
let path = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
do {
    let index = try Scanner(path: path).run()
    let root = index.root
    print("\(index.rootPath): \(root.allocSize) bytes (\(Format.bytes(root.allocSize))), \(root.fileCount) files, \(index.nodeCount) entries")
    print(String(format: "scanned in %.2fs, %d unreadable, %d skipped", index.duration, index.unreadableCount, index.skippedCount))
    for child in index.children(of: 0, limit: 12).items {
        let note = child.flags.contains(.skipped) ? " [skipped]" : child.flags.contains(.unreadable) ? " [unreadable]" : ""
        print("  \(Format.bytes(child.allocSize).padding(toLength: 10, withPad: " ", startingAt: 0)) \(child.name)\(note)")
    }
} catch {
    print("error: \(error.localizedDescription)")
    exit(1)
}
