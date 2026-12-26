import CoreBluetooth

/// Decides when to open and release the one Bluetooth channel Tandem uses.
///
/// macOS has only about 20 of these for the whole Mac, and does not take back one that was open when the radio slept.
/// So the channel is released before sleep, and none is opened during the short wakes macOS makes while asleep.
public struct ChannelSlot {
    public enum Action: Equatable { case publish, release(CBL2CAPPSM) }
    /// A backstop: whatever else goes wrong, Tandem can never use up the Mac's channels.
    public static let maxUnreleased = 4
    public private(set) var psm: CBL2CAPPSM?
    public private(set) var unreleased = 0
    private var on = false, asleep = false, opening = false
    public init() {}

    private mutating func openIfNeeded() -> [Action] {
        guard on, !asleep, !opening, psm == nil, unreleased < Self.maxUnreleased else { return [] }
        opening = true
        return [.publish]
    }
    private mutating func release() -> [Action] {
        guard let p = psm else { return [] }
        psm = nil
        return [.release(p)]
    }
    public mutating func radio(on now: Bool) -> [Action] {
        let was = on; on = now
        if !now { opening = false; if psm != nil { unreleased += 1; psm = nil }; return [] }   // too late to release it
        return was ? [] : openIfNeeded()
    }
    public mutating func willSleep() -> [Action] { asleep = true; return release() }
    public mutating func didWake() -> [Action] { asleep = false; return openIfNeeded() }
    public mutating func quit() -> [Action] { asleep = true; return release() }
    public mutating func published(_ p: CBL2CAPPSM) -> [Action] {
        opening = false; psm = p
        return asleep ? release() : []
    }
    public mutating func failed() { opening = false }
    /// Called now and then. A failed attempt uses nothing up, so trying again is safe.
    public mutating func retry() -> [Action] { openIfNeeded() }
}
