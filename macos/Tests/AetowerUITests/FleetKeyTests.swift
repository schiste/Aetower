import Foundation
import XCTest
@testable import AetowerUI

final class FleetKeyTests: XCTestCase {
    @MainActor
    func testPairingFailuresAndRemoval() async throws {
        struct Locked: Error {}
        @MainActor final class Store {
            var locked = true
            var item: FleetKey?
        }
        let store = Store()
        let pairing = FleetPairing(load: {
            if store.locked { throw Locked() }
            return store.item
        }, replace: { key in
            if store.locked { throw Locked() }
            store.item = key
        })
        pairing.refresh()
        XCTAssertTrue(pairing.unreadable)
        XCTAssertFalse(pairing.ready)
        store.locked = false
        pairing.refresh()
        XCTAssertFalse(pairing.unreadable)
        XCTAssertFalse(pairing.ready)
        pairing.save(try FleetKey.generate())
        XCTAssertTrue(pairing.ready)
        store.locked = true
        pairing.save(nil)
        XCTAssertNotNil(pairing.issue)
        XCTAssertNotNil(store.item)
        store.locked = false
        pairing.save(nil)
        XCTAssertNil(store.item)
        XCTAssertFalse(pairing.ready)
        XCTAssertNil(pairing.issue)
    }

    func testCanonicalCode() throws {
        let key = try FleetKey.generate()
        XCTAssertEqual(try FleetKey(code: key.code).code, key.code)
        XCTAssertNotEqual(try FleetKey.generate().code, key.code)
        for value in ["", "password", key.code + " ", Data(repeating: 0, count: 32).base64EncodedString()] {
            XCTAssertThrowsError(try FleetKey(code: value))
        }
    }
}
