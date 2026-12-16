import Foundation
import XCTest
@testable import ClientCore

final class UpdateDistributionTests: XCTestCase {
    func delivery(_ target: String = "darwin-aarch64") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schema_version": 1, "version": "1.2.3",
            "source": String(repeating: "a", count: 40), "target": target,
            "asset_name": "amplifier-unified-1.2.3-\(target).zip",
            "archive_sha256": String(repeating: "b", count: 64),
            "manifest_sha256": String(repeating: "c", count: 64)])
    }
    func testIndependentClientKeepsItsExistingChannel() {
        XCTAssertTrue(UpdateDistribution.permitsFeed(info: ["SUFeedURL": "https://example.invalid/qualification.xml"], hasHostDirectory: false, delivery: nil))
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: ["AmplifierDistribution": "full"], hasHostDirectory: false, delivery: nil))
    }
    func testThinPackageConfigurationRequiresBootstrapAndValidFeed() throws {
        var info: [String: Any] = ["AmplifierDistribution": "thin",
            "SUFeedURL": "https://example.invalid/releases/v1/appcast-full-darwin-aarch64.xml"]
        XCTAssertTrue(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: false, delivery: nil, hasBootstrapDirectory: true))
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: false, delivery: nil, hasBootstrapDirectory: false))
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: true, delivery: try delivery(), hasBootstrapDirectory: true))
        info["SUFeedURL"] = "https://example.invalid/releases/v1/appcast-thin.xml"
        XCTAssertTrue(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: false, delivery: nil, hasBootstrapDirectory: true))
        info["SUFeedURL"] = "https://example.invalid/releases/v1/appcast.xml"
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: false, delivery: nil, hasBootstrapDirectory: true))
        info["SUFeedURL"] = "https://example.invalid/releases/v1/appcast-full-darwin-x86_64.xml"
        info["AmplifierHostTarget"] = "darwin-x86_64"
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: false, delivery: nil, hasBootstrapDirectory: true))
    }
    func testFullPackageConfigurationPreservesPayloadAndTarget() throws {
        var info: [String: Any] = ["AmplifierDistribution": "full", "AmplifierHostTarget": "darwin-aarch64",
            "SUFeedURL": "https://example.invalid/releases/v1/appcast-full-darwin-aarch64.xml"]
        XCTAssertTrue(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: true, delivery: try delivery()))
        info["SUFeedURL"] = "https://example.invalid/releases/v1/appcast.xml"
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: true, delivery: try delivery()))
        info["AmplifierHostTarget"] = "darwin-x86_64"
        info["SUFeedURL"] = "https://example.invalid/releases/v1/appcast-full-darwin-x86_64.xml"
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: true, delivery: try delivery()))
        XCTAssertFalse(UpdateDistribution.permitsFeed(info: info, hasHostDirectory: true, delivery: Data("invalid".utf8)))
    }

    private func installation(_ name: String = "one") throws -> ManagedLocalInstallation {
        try ManagedLocalInstallation(root: "/fixtures/\(name)", home: "/fixtures/\(name)/data", origin: "https://localhost:8941")
    }
    private func observed(_ channel: String = "preview", ok: Bool = true, status: String = "observed") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["ok": ok, "status": status, "channel": channel, "message": channel])
    }
    private func saved(channel: String = "preview") throws -> SavedUpdateChannel {
        try SavedUpdateChannel(data: observed(channel), installation: installation(), target: "darwin-aarch64")
    }
    func testSavedChannelSelectsOnlyItsFixedTargetFeed() throws {
        for channel in ["recommended", "preview", "experimental"] {
            for target in ["darwin-aarch64", "darwin-x86_64"] {
                let value = try SavedUpdateChannel(data: observed(channel), installation: installation(), target: target)
                XCTAssertEqual(value.installation, try installation())
                XCTAssertEqual(value.channel, channel)
                XCTAssertEqual(value.target, target)
                XCTAssertEqual(value.feed.absoluteString,
                    "https://raw.githubusercontent.com/microsoft/amplifier-unified/release-channels/macos/\(channel)/appcast-full-\(target).xml")
            }
        }
    }
    func testThinDefaultUsesRecommendedFeedWithoutInventingLocalInstallation() throws {
        for target in ["darwin-aarch64", "darwin-x86_64"] {
            let value = try SavedUpdateChannel.defaultChannel(target: target)
            XCTAssertNil(value.installation)
            XCTAssertEqual(value.channel, "recommended")
            XCTAssertEqual(value.target, target)
            XCTAssertEqual(value.feed.absoluteString,
                "https://raw.githubusercontent.com/microsoft/amplifier-unified/release-channels/macos/recommended/appcast-full-\(target).xml")
            var gate = DesktopUpdateAdmission()
            let id = try XCTUnwrap(gate.begin(.manual, waitingForSession: false))
            XCTAssertTrue(gate.receive(id, channel: value))
            XCTAssertEqual(gate.continuation(sessionInProgress: false), .manual)
            XCTAssertEqual(gate.admit(.manual), value)
        }
    }
    func testThinDefaultRejectsUnsupportedOrMalformedTargets() {
        for target in ["", "darwin-arm64", "windows-x86_64", "../darwin-aarch64", "darwin-aarch64?other=1"] {
            XCTAssertThrowsError(try SavedUpdateChannel.defaultChannel(target: target))
        }
    }
    func testInvalidOrUnavailableSavedChannelHasNoGlobalFallback() throws {
        for channel in ["", "latest", "Preview", " preview", "../recommended", "preview?other=1"] {
            XCTAssertThrowsError(try SavedUpdateChannel(data: observed(channel), installation: installation(), target: "darwin-aarch64"))
        }
        for target in ["", "linux-aarch64", "darwin-arm64", "../darwin-aarch64"] {
            XCTAssertThrowsError(try SavedUpdateChannel(data: observed(), installation: installation(), target: target))
        }
        XCTAssertThrowsError(try SavedUpdateChannel(data: observed(ok: false), installation: installation(), target: "darwin-aarch64"))
        for status in ["unavailable", "resolved", "updated"] {
            XCTAssertThrowsError(try SavedUpdateChannel(data: observed(status: status), installation: installation(), target: "darwin-aarch64"))
        }
        XCTAssertThrowsError(try SavedUpdateChannel(data: Data("{}".utf8), installation: installation(), target: "darwin-aarch64"))
    }
    func testFeedNeedsNoCatalogRecipeOrRemoteOverride() throws {
        let minimal = try saved()
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: observed()) as? [String: Any])
        data["artifact"] = ["url": "https://example.invalid/global/recipe.json"]
        data["recipe"] = ["target": "linux-aarch64"]
        data["feed"] = "https://example.invalid/global/appcast.xml"
        let withUnrelatedFields = try SavedUpdateChannel(data: JSONSerialization.data(withJSONObject: data),
                                                         installation: installation(), target: "darwin-aarch64")
        XCTAssertEqual(withUnrelatedFields, minimal)
    }
    func testAutomaticAdmissionWaitsForBothLocalReadAndSessionInEitherOrder() throws {
        for resultFirst in [true, false] {
            var gate = DesktopUpdateAdmission()
            let id = try XCTUnwrap(gate.begin(.background, waitingForSession: true))
            if resultFirst { XCTAssertTrue(gate.receive(id, channel: try saved())) }
            else { gate.sessionFinished() }
            XCTAssertNil(gate.continuation(sessionInProgress: false))
            if resultFirst { gate.sessionFinished() }
            else { XCTAssertTrue(gate.receive(id, channel: try saved())) }
            XCTAssertNil(gate.continuation(sessionInProgress: true))
            XCTAssertEqual(gate.continuation(sessionInProgress: false), .background)
            XCTAssertNil(gate.continuation(sessionInProgress: false))
            XCTAssertNil(gate.admit(.manual))
            XCTAssertEqual(gate.admit(.background), try saved())
            XCTAssertNil(gate.admit(.background))
            XCTAssertFalse(gate.isPending)
        }
    }
    func testManualReadAndRacingScheduledCheckShareOneContinuation() throws {
        var gate = DesktopUpdateAdmission()
        let id = try XCTUnwrap(gate.begin(.manual, waitingForSession: false))
        XCTAssertNil(gate.begin(.manual, waitingForSession: false))
        gate.waitForSession() // Sparkle's scheduled check arrived during the read.
        XCTAssertNil(gate.begin(.background, waitingForSession: true))
        XCTAssertTrue(gate.receive(id, channel: try saved()))
        XCTAssertNil(gate.continuation(sessionInProgress: false))
        gate.sessionFinished()
        XCTAssertEqual(gate.continuation(sessionInProgress: false), .manual)
        XCTAssertNotNil(gate.admit(.manual))
        gate.sessionFinished() // A duplicate old completion cannot grant another.
        XCTAssertNil(gate.continuation(sessionInProgress: false))
    }
    func testSilentReadKeepsInformationKindThroughScheduledAdmissionRace() throws {
        var gate = DesktopUpdateAdmission()
        let id = try XCTUnwrap(gate.begin(.information, waitingForSession: false))
        gate.waitForSession()
        XCTAssertNil(gate.begin(.background, waitingForSession: true))
        XCTAssertTrue(gate.receive(id, channel: try saved()))
        XCTAssertNil(gate.continuation(sessionInProgress: false))
        gate.sessionFinished()
        XCTAssertEqual(gate.continuation(sessionInProgress: false), .information)
        XCTAssertNil(gate.admit(.manual), "A silent probe must not become an interactive check")
        XCTAssertNil(gate.admit(.background))
        XCTAssertEqual(gate.admit(.information), try saved())
        XCTAssertNil(gate.continuation(sessionInProgress: false))
        XCTAssertFalse(gate.isPending)
    }
    func testFailureCancellationAndLateResultsDoNotAdmitOrBlockANewCheck() throws {
        var gate = DesktopUpdateAdmission()
        let old = try XCTUnwrap(gate.begin(.information, waitingForSession: true))
        XCTAssertTrue(gate.cancel(old))
        XCTAssertFalse(gate.isPending)
        let current = try XCTUnwrap(gate.begin(.manual, waitingForSession: false))
        XCTAssertFalse(gate.cancel(old))
        XCTAssertFalse(gate.receive(old, channel: try saved()))
        XCTAssertNil(gate.continuation(sessionInProgress: false))
        XCTAssertTrue(gate.receive(current, channel: try saved()))
        XCTAssertFalse(gate.receive(current, channel: try saved(channel: "recommended")))
        XCTAssertEqual(gate.continuation(sessionInProgress: false), .manual)
        XCTAssertEqual(gate.admit(.manual)?.channel, "preview")
    }
    func testNewSessionAfterEarlierAdmissionNeedsOnlyALocalChannelRead() throws {
        var gate = DesktopUpdateAdmission()
        let first = try XCTUnwrap(gate.begin(.manual, waitingForSession: false))
        XCTAssertTrue(gate.receive(first, channel: try saved()))
        XCTAssertEqual(gate.continuation(sessionInProgress: false), .manual)
        XCTAssertEqual(gate.admit(.manual)?.channel, "preview")
        let next = try XCTUnwrap(gate.begin(.background, waitingForSession: true))
        XCTAssertNil(gate.admit(.background))
        XCTAssertTrue(gate.receive(next, channel: try saved(channel: "recommended")))
        gate.sessionFinished()
        XCTAssertEqual(gate.continuation(sessionInProgress: false), .background)
        XCTAssertEqual(gate.admit(.background)?.channel, "recommended")
    }
}
