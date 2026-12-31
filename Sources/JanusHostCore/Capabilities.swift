import Foundation
import JanusPolicy
import JanusProtocol

public protocol SessionStateProviding: Sendable {
    func currentSessionState() -> SessionState
}

public struct StaticSessionStateProvider: SessionStateProviding {
    public let state: SessionState

    public init(_ state: SessionState) {
        self.state = state
    }

    public func currentSessionState() -> SessionState {
        state
    }
}

public struct CapabilityPreflight: Sendable, Equatable {
    public let state: TCCState
    public let service: String?
    public let detailCode: String?

    public init(state: TCCState, service: String? = nil, detailCode: String? = nil) {
        self.state = state
        self.service = service
        self.detailCode = detailCode
    }

    public static let granted = CapabilityPreflight(state: .granted)
}

public struct CapabilityExecutionResult: Sendable {
    public let payload: JanusPayload
    public let attachedFD: Int32?

    public init(payload: JanusPayload, attachedFD: Int32? = nil) {
        self.payload = payload
        self.attachedFD = attachedFD
    }
}

public struct CapabilityError: Error, Sendable, Equatable {
    public let error: JanusError
    public let isHangFailure: Bool

    public init(error: JanusError, isHangFailure: Bool = false) {
        self.error = error
        self.isHangFailure = isHangFailure
    }

    public init(
        code: JanusErrorCode,
        service: String? = nil,
        detailCode: String? = nil,
        isHangFailure: Bool = false
    ) {
        self.error = JanusError(code: code, service: service, detailCode: detailCode)
        self.isHangFailure = isHangFailure
    }
}

public protocol CapabilityProvider: Sendable {
    var descriptor: CapabilityDescriptor { get }
    /// Whether this capability requires an unlocked Aqua GUI session.
    var requiresAquaSession: Bool { get }
    /// Promptless global permission check — NEVER triggers interactive TCC dialogs.
    func preflight() -> CapabilityPreflight
    /// Promptless per-target permission check (defaults to `preflight()`).
    func preflight(for target: AllowlistTarget) -> CapabilityPreflight
    func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult
}

public extension CapabilityProvider {
    var requiresAquaSession: Bool { true }
    func preflight(for target: AllowlistTarget) -> CapabilityPreflight {
        preflight()
    }
}

/// Immutable compile-time static registry of capabilities (no dynamic plugin loading).
public struct CapabilityRegistry: Sendable {
    private let providers: [String: any CapabilityProvider]

    public init(providers: [any CapabilityProvider]) {
        var map: [String: any CapabilityProvider] = [:]
        for provider in providers {
            map[provider.descriptor.name] = provider
        }
        self.providers = map
    }

    public func provider(for operation: String) -> (any CapabilityProvider)? {
        providers[operation]
    }

    public func descriptors() -> [CapabilityDescriptor] {
        providers.values.map(\.descriptor).sorted { $0.name < $1.name }
    }

    public func allProviders() -> [any CapabilityProvider] {
        providers.values.sorted { $0.descriptor.name < $1.descriptor.name }
    }
}
