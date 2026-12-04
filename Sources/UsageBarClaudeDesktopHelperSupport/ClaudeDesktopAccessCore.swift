import Darwin
import Foundation
import Security

public typealias KeychainQueryFn = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
public typealias GetInteractionFn = @Sendable (UnsafeMutablePointer<DarwinBoolean>) -> OSStatus
public typealias SetInteractionFn = @Sendable (Bool) -> OSStatus
public typealias SymbolResolverFn = @Sendable () -> CFString?
public typealias HandlerInstallerFn = @Sendable () -> Bool

public enum AccessMode: String, Sendable {
    case check = "--check", authorize = "--authorize"
    public var deadlineSeconds: UInt32 { self == .check ? 5 : 180 }
    public var allowsInteraction: Bool { self == .authorize }
}

public struct AccessOutcome: Equatable, Sendable {
    public let token: String, statusCode: OSStatus
    public var exitCode: Int32 { token == "accessible" ? 0 : 1 }
    public static func accessible(_ s: OSStatus) -> Self { .init(token: "accessible", statusCode: s) }
    public static func missing(_ s: OSStatus) -> Self { .init(token: "missing", statusCode: s) }
    public static func permissionRequired(_ s: OSStatus) -> Self { .init(token: "permission-required", statusCode: s) }
    public static func declined(_ s: OSStatus) -> Self { .init(token: "declined", statusCode: s) }
    public static func invalidData(_ s: OSStatus) -> Self { .init(token: "invalid-data", statusCode: s) }
    public static func interactionControlFailed(_ s: OSStatus) -> Self { .init(token: "interaction-control-failed", statusCode: s) }
    public static func interactionRestoreFailed(_ s: OSStatus) -> Self { .init(token: "interaction-restore-failed", statusCode: s) }
    public static func suppressionUnavailable(_ s: OSStatus) -> Self { .init(token: "suppression-unavailable", statusCode: s) }
    public static func other(_ s: OSStatus) -> Self { .init(token: "other", statusCode: s) }
}

public let installDeadlineHandler: HandlerInstallerFn = {
    var action = sigaction()
    action.__sigaction_u.__sa_handler = { _ in Darwin._exit(124) }
    sigemptyset(&action.sa_mask)
    action.sa_flags = 0
    guard sigaction(SIGALRM, &action, nil) == 0 else { return false }

    var unblockMask = sigset_t()
    sigemptyset(&unblockMask)
    sigaddset(&unblockMask, SIGALRM)
    return sigprocmask(SIG_UNBLOCK, &unblockMask, nil) == 0
}

public let defaultSymbolResolver: SymbolResolverFn = {
    guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW) else { return nil }
    defer { dlclose(handle) }
    guard let sym = dlsym(handle, "kSecUseAuthenticationUIFail") else { return nil }
    return sym.assumingMemoryBound(to: CFString?.self).pointee
}

public let defaultKeychainQuery: KeychainQueryFn = { SecItemCopyMatching($0, $1) }
public let defaultGetInteraction: GetInteractionFn = { SecKeychainGetUserInteractionAllowed($0) }
public let defaultSetInteraction: SetInteractionFn = { SecKeychainSetUserInteractionAllowed($0) }

public func runAccessCheck(
    mode: AccessMode,
    queryFn: KeychainQueryFn = defaultKeychainQuery,
    getInteractionFn: GetInteractionFn = defaultGetInteraction,
    setInteractionFn: SetInteractionFn = defaultSetInteraction,
    symbolResolver: SymbolResolverFn = defaultSymbolResolver,
    handlerInstaller: HandlerInstallerFn = installDeadlineHandler,
    deadlineSeconds: UInt32? = nil
) -> AccessOutcome {
    guard handlerInstaller() else { return .interactionControlFailed(errSecInternalComponent) }
    alarm(deadlineSeconds ?? mode.deadlineSeconds)
    defer { alarm(0) }

    var uiFailValue: CFString? = nil
    if mode == .check {
        guard let resolved = symbolResolver() else { return .suppressionUnavailable(0) }
        uiFailValue = resolved
    }

    var priorState = DarwinBoolean(true)
    let getStatus = getInteractionFn(&priorState)
    guard getStatus == errSecSuccess else { return .interactionControlFailed(getStatus) }

    let setStatus = setInteractionFn(mode.allowsInteraction)
    guard setStatus == errSecSuccess else {
        let restoreStatus = setInteractionFn(priorState.boolValue)
        return restoreStatus != errSecSuccess ? .interactionRestoreFailed(restoreStatus) : .interactionControlFailed(setStatus)
    }

    var queryDict: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "Claude Safe Storage",
        kSecMatchLimit: kSecMatchLimitOne,
        kSecReturnData: kCFBooleanTrue as Any
    ]
    if let uiFailValue = uiFailValue { queryDict[kSecUseAuthenticationUI] = uiFailValue }

    var item: CFTypeRef? = nil
    let queryStatus = queryFn(queryDict as CFDictionary, &item)

    let restoreStatus = setInteractionFn(priorState.boolValue)
    guard restoreStatus == errSecSuccess else { return .interactionRestoreFailed(restoreStatus) }

    switch queryStatus {
    case errSecSuccess:
        guard let data = item as? Data, !data.isEmpty, data.count <= 1024 else { return .invalidData(0) }
        return .accessible(0)
    case errSecItemNotFound: return .missing(queryStatus)
    case errSecAuthFailed, errSecInteractionNotAllowed: return .permissionRequired(queryStatus)
    case errSecUserCanceled: return .declined(queryStatus)
    default: return .other(queryStatus)
    }
}

public func dispatchAccessCLI(
    args: [String],
    runCheck: (AccessMode) -> AccessOutcome = { runAccessCheck(mode: $0) },
    printOutput: (String) -> Void = { print($0) },
    printError: (String) -> Void = { fputs($0, stderr) }
) -> Int32 {
    guard args.count == 2, let mode = AccessMode(rawValue: args[1]) else {
        printError("Usage: claude-desktop-access <--check|--authorize>\n")
        return 2
    }
    let outcome = runCheck(mode)
    printOutput("\(outcome.token) \(outcome.statusCode)")
    return outcome.exitCode
}
