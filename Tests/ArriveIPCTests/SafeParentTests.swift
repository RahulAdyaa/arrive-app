import Darwin
import Testing
@testable import ArriveIPC

/// A home folder can be on another disk, whose top folder administrators may
/// change, like /Applications. They can change everything else on it anyway.
@Test func onlyRootTheOwnerAndAdministratorsMayChangeAParent() {
    func safe(_ mode: Int, _ uid: uid_t, _ gid: gid_t) -> Bool { HubPaths.isSafeParent(mode: mode_t(mode), uid: uid, gid: gid, me: 501) }
    #expect(safe(0o755, 0, 0) && safe(0o755, 501, 20) && safe(0o700, 501, 20))
    #expect(safe(0o1777, 0, 0))
    #expect(safe(0o775, 0, 80))
    #expect(!safe(0o777, 0, 80) && !safe(0o775, 0, 20) && !safe(0o775, 501, 20) && !safe(0o775, 501, 80))
    #expect(!safe(0o755, 502, 20) && !safe(0o1777, 501, 20))
}
