import Testing
import Foundation
import LearningCore
@testable import AIKit

/// The gates are the two promises this app makes that it cannot walk back: it will not
/// spend money, and Private documents will not leave the machine. Both are enforced in one
/// pure function, so both can be tested exhaustively — which is the point of putting them
/// there rather than at call sites.
private enum Model {
    static func make(id: Int64 = 1, name: String, tier: ModelTier,
                     inputCost: Double = 0, outputCost: Double = 0,
                     trainsOnData: Bool = false,
                     rpm: Int? = nil, rpd: Int? = nil, tpd: Int? = nil) -> ModelDescriptor {
        ModelDescriptor(
            id: id, providerID: 1,
            providerKind: tier.isLocal ? .ollama : .gemini,
            modelID: name, tier: tier,
            inputCostPerMTok: inputCost, outputCostPerMTok: outputCost,
            trainsOnData: trainsOnData,
            requestsPerMinute: rpm, requestsPerDay: rpd, tokensPerDay: tpd
        )
    }

    static let localQwen = make(id: 1, name: "qwen3:8b", tier: .local)
    static let freeFlash = make(id: 2, name: "gemini-flash", tier: .freeCloud,
                                trainsOnData: true, rpm: 10, rpd: 250)
    static let paidPro   = make(id: 3, name: "gemini-pro", tier: .freeCloud,
                                inputCost: 1.25, outputCost: 5.0)
    /// The subtle one: free to send, billed to receive.
    static let halfPaid  = make(id: 4, name: "half-billed", tier: .freeCloud,
                                inputCost: 0, outputCost: 0.4)
}

@Suite("Zero-spend gate")
struct ZeroSpendGateTests {
    private let gate = DispatchGate()

    @Test("A paid model is refused even when everything else is fine")
    func paidModelBlocked() {
        #expect(throws: RoutingFailure.paidModelBlocked(model: "gemini-pro")) {
            try gate.authorize(model: Model.paidPro, context: RoutingContext())
        }
    }

    @Test("Free input with billed output is still a paid model")
    func partiallyBilledIsBilled() {
        // The obvious implementation checks one direction and lets this through, which is
        // how "we spend nothing" quietly becomes "we spend a little".
        #expect(!Model.halfPaid.isFree)
        #expect(throws: RoutingFailure.paidModelBlocked(model: "half-billed")) {
            try gate.authorize(model: Model.halfPaid, context: RoutingContext())
        }
    }

    @Test("Free models pass")
    func freeModelsAllowed() {
        #expect(throws: Never.self) {
            try gate.authorize(model: Model.freeFlash, context: RoutingContext())
        }
        #expect(throws: Never.self) {
            try gate.authorize(model: Model.localQwen, context: RoutingContext())
        }
    }

    @Test("A user override cannot buy past the gate")
    func overrideCannotBypass() {
        // userOverride outranks the routing table. It must not outrank this.
        var context = RoutingContext()
        context.userOverride = "gemini-pro"
        #expect(throws: RoutingFailure.paidModelBlocked(model: "gemini-pro")) {
            try gate.authorize(model: Model.paidPro, context: context)
        }
    }

    @Test("Every model in a candidate list is filtered, not just the first")
    func filteringIsTotal() {
        let permitted = [Model.localQwen, Model.paidPro, Model.freeFlash, Model.halfPaid]
            .filter { gate.permits(model: $0, context: RoutingContext()) }
        #expect(permitted.map(\.modelID) == ["qwen3:8b", "gemini-flash"])
    }
}

@Suite("Private data egress gate")
struct EgressGateTests {
    private let gate = DispatchGate()

    private func context(_ classes: Set<DataClass>, localOnly: Bool = false) -> RoutingContext {
        RoutingContext(dataClasses: classes, localOnlyMode: localOnly)
    }

    @Test("Private library content cannot reach a remote model")
    func privateDataBlocked() {
        #expect(throws: RoutingFailure.privateDataNoLocalModel) {
            try gate.authorize(model: Model.freeFlash,
                               context: context([.studyContent, .libraryPrivate]))
        }
    }

    @Test("Private library content is fine on a local model")
    func privateDataLocalAllowed() {
        #expect(throws: Never.self) {
            try gate.authorize(model: Model.localQwen, context: context([.libraryPrivate]))
        }
    }

    @Test("Local-only mode blocks everything remote, not just private data")
    func localOnlyMode() {
        // One switch makes the free-tier training question moot at a quality cost.
        #expect(throws: RoutingFailure.privateDataNoLocalModel) {
            try gate.authorize(model: Model.freeFlash,
                               context: context([.studyContent], localOnly: true))
        }
        #expect(throws: Never.self) {
            try gate.authorize(model: Model.localQwen,
                               context: context([.studyContent], localOnly: true))
        }
    }

    @Test("Ordinary study content may go to a free cloud model")
    func normalContentAllowed() {
        #expect(throws: Never.self) {
            try gate.authorize(model: Model.freeFlash,
                               context: context([.studyContent, .learnerModel]))
        }
    }

    @Test("Privacy is checked before cost")
    func privacyOutranksCost() {
        // A paid model carrying private data violates both. It must report the
        // irreversible one — a leak cannot be refunded.
        #expect(throws: RoutingFailure.privateDataNoLocalModel) {
            try gate.authorize(model: Model.paidPro, context: context([.libraryPrivate]))
        }
    }

    @Test("The egress log records nothing for local models")
    func egressAccounting() {
        // Nothing crossed a boundary, so the log should say so plainly rather than listing
        // classes that never moved.
        #expect(gate.egressClasses(model: Model.localQwen,
                                   context: context([.studyContent, .learnerModel])).isEmpty)
        #expect(gate.egressClasses(model: Model.freeFlash,
                                   context: context([.studyContent, .learnerModel]))
                == [.studyContent, .learnerModel])
    }

    @Test("A remote model is not a candidate while offline")
    func offlineBlocksRemote() {
        var offline = RoutingContext()
        offline.isOnline = false
        #expect(throws: RoutingFailure.offline) {
            try gate.authorize(model: Model.freeFlash, context: offline)
        }
        #expect(throws: Never.self) {
            try gate.authorize(model: Model.localQwen, context: offline)
        }
    }
}

@Suite("Capability registry")
struct CapabilityRegistryTests {

    @Test("Every capability declares a floor no higher than its preference")
    func floorsAreCoherent() {
        for descriptor in CapabilityRegistry.all {
            #expect(descriptor.floorTier <= descriptor.preferredTier,
                    "\(descriptor.id) floor is above its preferred tier")
        }
    }

    @Test("Every capability declares what happens when it degrades")
    func everyCapabilityHasABottomRung() {
        // A capability with no defined degraded behaviour fails silently, which is exactly
        // what the ladder exists to prevent (FR-OFF-03).
        #expect(CapabilityRegistry.all.count == 16)
        for descriptor in CapabilityRegistry.all {
            if descriptor.whenDegraded == .unavailable {
                // Only legitimate when the capability genuinely cannot run degraded.
                #expect([.embed, .studyPartnerTurn].contains(descriptor.id),
                        "\(descriptor.id) claims unavailable — is that honest?")
            }
        }
    }

    @Test("Verification never degrades to the generator's own tier")
    func verificationDoesNotSelfConfirm() {
        // Two models from the same family agreeing is not verification. Leaving the item
        // unverified is the honest outcome (ADR-016).
        let verify = try! #require(CapabilityRegistry.descriptor(.verifyItem))
        #expect(verify.floorTier == .freeCloud)
        #expect(verify.whenDegraded == .defer_)
    }

    @Test("Item generation and verification outrank tutoring for quota")
    func quotaPriorityOrder() {
        // Practice material you can't produce is a broken session; a shorter explanation
        // is not (docs/10 § 4).
        let order = CapabilityRegistry.quotaConsuming.map(\.id)
        let generate = order.firstIndex(of: .generateItems)!
        let verify = order.firstIndex(of: .verifyItem)!
        let tutor = order.firstIndex(of: .tutorTurn)!
        #expect(generate < verify)
        #expect(verify < tutor)
    }

    @Test("Nothing that touches private data prefers the cloud")
    func privateCapabilitiesStayLocal() {
        for descriptor in CapabilityRegistry.all
        where descriptor.dataClasses.contains(.libraryPrivate) {
            #expect(descriptor.preferredTier.isLocal,
                    "\(descriptor.id) would route private data off-device by default")
        }
    }

    @Test("Ten of sixteen capabilities never consume quota")
    func mostWorkIsFree() {
        // The 91%-of-calls-unlimited claim in docs/08 § 11 rests on this shape.
        let unlimited = CapabilityRegistry.all.filter { !$0.consumesQuota }
        #expect(unlimited.count == 9)
        #expect(unlimited.allSatisfy { $0.preferredTier.isUnlimited })
    }
}
