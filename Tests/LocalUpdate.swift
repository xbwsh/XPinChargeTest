import Foundation

@main
struct LocalUpdate {
    @MainActor static func main() async throws {
        let zip = URL(fileURLWithPath: CommandLine.arguments[1])
        let sig = zip.appendingPathExtension("sig")
        let prepared = try await UpdateInstaller.prepareLocal(zipURL: zip, signatureURL: sig) { _, _ in }
        defer { try? FileManager.default.removeItem(at: prepared.workDirectory) }
        precondition(prepared.release.version == CommandLine.arguments[2])
        let invalid = prepared.workDirectory.appendingPathComponent("invalid.sig")
        try Data(repeating: 0, count: 64).write(to: invalid)
        do {
            _ = try await UpdateInstaller.prepareLocal(zipURL: zip, signatureURL: invalid) { _, _ in }
            fatalError("Unexpected signature acceptance")
        } catch UpdateInstallError.invalidSignature {}
        print("PASS signed archive staging and invalid signature rejection")
    }
}
