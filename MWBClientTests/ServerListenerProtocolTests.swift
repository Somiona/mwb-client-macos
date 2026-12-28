import XCTest
@testable import MWBClient

final class ServerListenerProtocolTests: XCTestCase {
    func testHeartbeatResponseTypesMatchPowerToysSequence() {
        XCTAssertNil(ServerListener.heartbeatResponseType(for: .heartbeat))
        XCTAssertEqual(ServerListener.heartbeatResponseType(for: .heartbeatEx), .heartbeatExL2)
        XCTAssertEqual(ServerListener.heartbeatResponseType(for: .heartbeatExL2), .heartbeatExL3)
        XCTAssertNil(ServerListener.heartbeatResponseType(for: .heartbeatExL3))
    }
}
