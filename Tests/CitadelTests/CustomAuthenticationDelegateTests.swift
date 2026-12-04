import NIO
import NIOSSH
import XCTest
import Citadel

/// Nebula 补丁⑥：.custom 委托须收到每一轮询问（含服务器拒绝后带回的允许方式列表）
final class CustomAuthenticationDelegateTests: XCTestCase {
    private final class RecordingDelegate: NIOSSHClientUserAuthenticationDelegate {
        var calls: [NIOSSHAvailableUserAuthenticationMethods] = []

        func nextAuthenticationType(
            availableMethods: NIOSSHAvailableUserAuthenticationMethods,
            nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
        ) {
            calls.append(availableMethods)
            nextChallengePromise.succeed(nil)
        }
    }

    func testCustomDelegateReceivesEveryRound() {
        let loop = EmbeddedEventLoop()
        let recorder = RecordingDelegate()
        let method = SSHAuthenticationMethod.custom(recorder)
        let rounds: [NIOSSHAvailableUserAuthenticationMethods] = [.all, .publicKey, .password]
        for methods in rounds {
            let promise = loop.makePromise(of: NIOSSHUserAuthenticationOffer?.self)
            var outcome: Result<NIOSSHUserAuthenticationOffer?, Error>?
            promise.futureResult.whenComplete { outcome = $0 }
            method.nextAuthenticationType(availableMethods: methods, nextChallengePromise: promise)
            switch outcome {
            case .success(let offer):
                XCTAssertNil(offer)
            default:
                XCTFail("custom 委托之外的结果：\(String(describing: outcome))")
            }
        }
        XCTAssertEqual(recorder.calls, rounds)
    }

    func testUserImplementationStillFailsAfterSingleOffer() {
        let loop = EmbeddedEventLoop()
        let method = SSHAuthenticationMethod.passwordBased(username: "u", password: "p")
        let first = loop.makePromise(of: NIOSSHUserAuthenticationOffer?.self)
        var firstOffer: NIOSSHUserAuthenticationOffer??
        first.futureResult.whenSuccess { firstOffer = $0 }
        method.nextAuthenticationType(availableMethods: .all, nextChallengePromise: first)
        XCTAssertNotNil(firstOffer ?? nil)

        let second = loop.makePromise(of: NIOSSHUserAuthenticationOffer?.self)
        var secondError: Error?
        second.futureResult.whenFailure { secondError = $0 }
        method.nextAuthenticationType(availableMethods: .password, nextChallengePromise: second)
        XCTAssertNotNil(secondError)
    }
}
