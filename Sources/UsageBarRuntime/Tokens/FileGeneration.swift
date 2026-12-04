import Darwin
import Foundation

struct FileGeneration: Equatable, Sendable {
    let device: Int64
    let inode: UInt64
    let size: Int64
    let modified: timespec
    let changed: timespec // st_mtimespec and st_ctimespec

    init(_ st: stat) {
        self.device = Int64(st.st_dev)
        self.inode = UInt64(st.st_ino)
        self.size = Int64(st.st_size)
        self.modified = st.st_mtimespec
        self.changed = st.st_ctimespec
    }

    static func == (lhs: FileGeneration, rhs: FileGeneration) -> Bool {
        lhs.device == rhs.device &&
        lhs.inode == rhs.inode &&
        lhs.size == rhs.size &&
        lhs.modified.tv_sec == rhs.modified.tv_sec &&
        lhs.modified.tv_nsec == rhs.modified.tv_nsec &&
        lhs.changed.tv_sec == rhs.changed.tv_sec &&
        lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }
}
