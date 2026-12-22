import Foundation

if CommandLine.arguments.count == 2 {
    let directory = URL(fileURLWithPath: CommandLine.arguments[1])
    guard try claimInstance(in: directory) else { exit(0) }
    // Hold until the parent closes the pipe.
    _ = FileHandle.standardInput.readDataToEndOfFile()
    exit(0)
}

let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: directory) }
let gates = (0..<16).map { _ in Pipe() }
let children = try gates.map { gate -> Process in
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = [directory.path]
    child.standardInput = gate
    try child.run()
    return child
}
let deadline = Date().addingTimeInterval(10)
while children.filter({ $0.isRunning }).count > 1 && Date() < deadline {
    Thread.sleep(forTimeInterval: 0.02)
}
precondition(children.filter { $0.isRunning }.count == 1)
let blocked = try claimInstance(in: directory)
precondition(!blocked)
for gate in gates { gate.fileHandleForWriting.closeFile() }
for child in children {
    child.waitUntilExit()
    precondition(child.terminationStatus == 0)
}
let restarted = try claimInstance(in: directory)
precondition(restarted)
print("16 concurrent starts, one owner, successful restart")
