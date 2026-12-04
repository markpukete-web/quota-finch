import Foundation

enum AntigravityPortFiltering {
    /// Validates TCP ports are in the valid range [1, 65535], deduplicates them,
    /// and returns them in ascending numerical order.
    static func filterAndSortValidTCPPorts(_ rawPorts: [Int]) -> [Int] {
        Array(Set(rawPorts.filter { $0 >= 1 && $0 <= 65535 })).sorted()
    }
}
