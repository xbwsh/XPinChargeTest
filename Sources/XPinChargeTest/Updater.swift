import Foundation
import XPinCore

typealias UpdateSource = XPinCore.UpdateSource
typealias UpdateRelease = XPinCore.UpdateRelease
typealias UpdateChannelResult = XPinCore.UpdateChannelResult
typealias UpdateCheckResult = XPinCore.UpdateCheckResult
typealias PreparedUpdate = XPinCore.PreparedUpdate
typealias UpdateInstallError = XPinCore.UpdateInstallError
typealias UpdateError = XPinCore.UpdateError
typealias UpdateService = XPinCore.UpdateService<UpdateProfile>
typealias UpdateInstaller = XPinCore.UpdateInstaller<UpdateProfile>

enum UpdateProfile: UpdateConfiguration {
    static let application = "XPinChargeTest"
    static let architecture = UpdateTransaction.architecture
    static let root = UpdateTransaction.root
    static let repository = "xbwsh/XPinChargeTest"
    static let giteeRepository = "xbwsh/XPinChargeTest"
    /// Ed25519 public key for verifying in-app update archives.
    /// The matching private key stays outside the repository at
    /// `~/.config/xpinchargetest/update-signing-key.pem`.
    static let updatePublicKeyBase64 = "wOmo5B66CUAHvJlZlkELRNJs6yI6WI/6XGOCZknjRvA="

    static let defaultAPIMirrors: [String] = []
    static let defaultDownloadMirrors: [String] = []

    static func validate(_ app: URL, version: String?) throws -> String {
        try UpdateTransaction.validate(app, version: version)
    }
}
