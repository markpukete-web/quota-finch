import UsageBarDomain

/// Runtime diagnostic capability required by the multi-provider runtime.
/// Extends coordinator diagnostics with runtime-level informational logging
/// (e.g. process inspection observations like zero listening sockets).
public protocol RuntimeDiagnostics: CoordinatorDiagnostics {
    func logInfo(_ message: String)
}
