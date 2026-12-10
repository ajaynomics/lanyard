import XCTest

/// Allow on a card asks for the phone's owner first, and only Allow (#602):
/// someone else holding an unlocked phone can't allow what an agent asked.
final class AllowGateTests: XCTestCase {
    @MainActor
    func testARefusedOwnerSendsNothing() async {
        let asked = Asked()
        let gate = AllowGate(authenticate: { reason in
            asked.reasons.append(reason)
            return false
        })

        var sent: [String] = []
        let went = await gate.choose("allow") { sent.append($0) }

        XCTAssertFalse(went, "the buttons are offered again")
        XCTAssertEqual(sent, [], "Face ID refused or cancelled: no answer reaches the page")
        XCTAssertEqual(asked.reasons.count, 1)
    }

    @MainActor
    func testAConfirmedOwnerSendsAllowOnce() async {
        let asked = Asked()
        let gate = AllowGate(authenticate: { reason in
            asked.reasons.append(reason)
            return true
        })

        var sent: [String] = []
        let went = await gate.choose("allow") { sent.append($0) }

        XCTAssertTrue(went)
        XCTAssertEqual(sent, ["allow"])
        XCTAssertEqual(asked.reasons, ["Allow what your agent asked."], "iOS shows why it asks")
    }

    @MainActor
    func testDenyNeverAsks() async {
        let asked = Asked()
        let gate = AllowGate(authenticate: { reason in
            asked.reasons.append(reason)
            return false
        })

        var sent: [String] = []
        let went = await gate.choose("deny") { sent.append($0) }

        XCTAssertTrue(went)
        XCTAssertEqual(sent, ["deny"], "refusing is always safe")
        XCTAssertEqual(asked.reasons, [], "no Face ID for Deny")
    }
}

/// What the stand-in authenticator was asked.
private final class Asked {
    var reasons: [String] = []
}
