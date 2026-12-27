import Darwin
import Foundation

final class BackendDiagnostics {
    private let machineReadable: Bool
    private let fileHandle: FileHandle?

    init(sessionDirectory: URL?, machineReadable: Bool) {
        self.machineReadable = machineReadable
        if machineReadable, let sessionDirectory {
            let path = sessionDirectory.appendingPathComponent("backend-diagnostics.log")
            if !FileManager.default.fileExists(atPath: path.path) {
                FileManager.default.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let descriptor = open(path.path, O_WRONLY | O_APPEND | O_CLOEXEC, 0o600)
            fileHandle = descriptor >= 0 ? FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) : nil
        } else {
            fileHandle = nil
        }
    }

    var processStandardError: FileHandle {
        guard machineReadable else { return FileHandle.standardError }
        return fileHandle ?? FileHandle.nullDevice
    }

    func write(_ message: String) {
        guard machineReadable else {
            printError(message)
            return
        }
        guard let data = (message + "\n").data(using: .utf8) else { return }
        try? fileHandle?.write(contentsOf: data)
    }

    func close() {
        try? fileHandle?.close()
    }
}
