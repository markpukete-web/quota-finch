import Foundation
import UsageBarDomain

public struct CodexCredentialObservation: Sendable {
    public let accessToken: SecretString
    public let accountID: SecretString
    public let authMode: String

    public init(accessToken: SecretString, accountID: SecretString, authMode: String) {
        self.accessToken = accessToken
        self.accountID = accountID
        self.authMode = authMode
    }
}

public protocol CodexCredentialSource: Sendable {
    func currentCredential(intent: Intent) throws -> CodexCredentialObservation
}

extension CodexCredentialSource {
    public func currentCredential() throws -> CodexCredentialObservation {
        try currentCredential(intent: .scheduled)
    }
}
