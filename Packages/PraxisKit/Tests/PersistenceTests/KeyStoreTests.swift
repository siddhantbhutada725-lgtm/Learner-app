import Testing
import Security
import Foundation
@testable import Persistence

@Suite("KeyStore")
struct KeyStoreTests {

    @Test("Only known keychain unavailability statuses use the container fallback")
    func fallbackStatuses() {
        #expect(KeyStore.canUseContainerFallback(for: -34018))
        #expect(KeyStore.canUseContainerFallback(for: errSecUserCanceled))
        #expect(KeyStore.canUseContainerFallback(for: errSecInteractionNotAllowed))
        #expect(!KeyStore.canUseContainerFallback(for: errSecDecode))
    }

    @Test("A Swift Testing process is identified without touching Keychain")
    func testHarnessDetection() {
        #expect(KeyStore.isTestHarness([
            "XCTestConfigurationFilePath": "/tmp/xctest.xctestconfiguration"
        ]))
        #expect(!KeyStore.isTestHarness([:]))
    }

    @Test("SwiftPM test executables never enter Keychain")
    func testProcessDetection() {
        #expect(KeyStore.isTestExecutable(
            "/tmp/swiftpm-testing-helper"))
        #expect(KeyStore.isTestExecutable(
            "/.build/x86_64-apple-macosx/debug/PersistenceTests.xctest"))
        #expect(!KeyStore.isTestExecutable(
            "/Praxis.app/Contents/MacOS/Praxis"))
    }
}
