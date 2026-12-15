// SPDX-License-Identifier: 0BSD

import Foundation
import GameController

/// Family badge shown next to a physical controller.
public enum ControllerKind: String, Equatable, Sendable, CaseIterable {
    case xbox = "Xbox"
    case dualSense = "DualSense"
    case dualShock = "DualShock"
    case backbone = "Backbone"
    case joyCon = "Joy-Con"
    case switchPro = "Switch Pro"
    case generic = "Controller"

    /// Classifies from `GCController.vendorName` / `productCategory` (Apple's strings, e.g. "Xbox One",
    /// "DualSense", "Joy-Con (L/R)"). Backbone is checked first because it reports itself by vendor name.
    public static func classify(name: String?, productCategory: String?) -> ControllerKind {
        let text = "\(name ?? "") \(productCategory ?? "")".lowercased()
        if text.contains("backbone") { return .backbone }
        if text.contains("xbox") { return .xbox }
        if text.contains("dualsense") { return .dualSense }
        if text.contains("dualshock") { return .dualShock }
        if text.contains("joy-con") || text.contains("joycon") { return .joyCon }
        if text.contains("switch pro") || text.contains("pro controller") { return .switchPro }
        return .generic
    }
}

/// One Xbox 360 player slot (`P1`...`P4`) as shown in the UI.
public struct ControllerSlotInfo: Equatable, Sendable, Identifiable {
    /// 0-based slot index; `P1` is 0.
    public var slot: Int
    /// Stable identity of the controller holding this slot, or `nil` when the slot is empty.
    public var controllerID: String?
    public var name: String?
    public var kind: ControllerKind?
    /// `0...1`, or `nil` when the controller reports no battery.
    public var batteryLevel: Float?
    /// `false` while the slot is reserved for a sleeping/disconnected controller.
    public var isConnected: Bool

    public var id: Int { slot }
    public var label: String { "P\(slot + 1)" }
    public var isEmpty: Bool { controllerID == nil }

    public init(
        slot: Int,
        controllerID: String? = nil,
        name: String? = nil,
        kind: ControllerKind? = nil,
        batteryLevel: Float? = nil,
        isConnected: Bool = false
    ) {
        self.slot = slot
        self.controllerID = controllerID
        self.name = name
        self.kind = kind
        self.batteryLevel = batteryLevel
        self.isConnected = isConnected
    }
}

/// Pure slot state machine: up to four players, stable across sleep/reconnect, swappable.
///
/// Rules for a controller that connects:
/// 1. Already holds a slot (same id) -> reconnects in place.
/// 2. A disconnected slot was held by the same model name -> adopts it (controllers that wake from
///    sleep often come back as a new object, so the name is the best stable hint).
/// 3. First empty slot.
/// 4. First disconnected (reserved) slot -> a live player beats a sleeping reservation.
/// 5. Otherwise it waits in `overflow` (5th+ controller) and is promoted when a slot frees up.
public struct ControllerSlotAssigner: Equatable, Sendable {
    public static let maxPlayers = 4

    public private(set) var slots: [ControllerSlotInfo]
    /// Connected controllers with no slot, oldest first.
    public private(set) var overflow: [ControllerSlotInfo] = []

    public init() {
        slots = (0..<Self.maxPlayers).map { ControllerSlotInfo(slot: $0) }
    }

    public var connectedPhysicalCount: Int {
        slots.filter(\.isConnected).count + overflow.count
    }

    public func slot(of controllerID: String) -> Int? {
        slots.firstIndex { $0.controllerID == controllerID }
    }

    /// Returns the slot the controller now holds, or `nil` if it went to overflow.
    @discardableResult
    public mutating func connect(
        id: String,
        name: String?,
        kind: ControllerKind,
        batteryLevel: Float? = nil
    ) -> Int? {
        if let index = slot(of: id) {
            fill(index, id: id, name: name, kind: kind, battery: batteryLevel)
            return index
        }
        if overflow.contains(where: { $0.controllerID == id }) { return nil }
        let target = slots.firstIndex { !$0.isConnected && !$0.isEmpty && $0.name == name && name != nil }
            ?? slots.firstIndex(where: \.isEmpty)
            ?? slots.firstIndex { !$0.isConnected }
        guard let target else {
            overflow.append(ControllerSlotInfo(
                slot: -1, controllerID: id, name: name, kind: kind, batteryLevel: batteryLevel, isConnected: true
            ))
            return nil
        }
        fill(target, id: id, name: name, kind: kind, battery: batteryLevel)
        return target
    }

    /// Keeps the slot reserved (sleeping pad), unless an overflow controller is waiting for it.
    public mutating func disconnect(id: String) {
        overflow.removeAll { $0.controllerID == id }
        guard let index = slot(of: id) else { return }
        slots[index].isConnected = false
        if !overflow.isEmpty {
            let next = overflow.removeFirst()
            fill(index, id: next.controllerID!, name: next.name, kind: next.kind ?? .generic, battery: next.batteryLevel)
        }
    }

    /// Clears a disconnected slot's reservation. Connected slots are left alone.
    public mutating func forget(slot index: Int) {
        guard slots.indices.contains(index), !slots[index].isConnected else { return }
        slots[index] = ControllerSlotInfo(slot: index)
    }

    public mutating func swap(_ a: Int, _ b: Int) {
        guard slots.indices.contains(a), slots.indices.contains(b), a != b else { return }
        slots.swapAt(a, b)
        slots[a].slot = a
        slots[b].slot = b
    }

    public mutating func updateBattery(id: String, level: Float?) {
        if let index = slot(of: id) { slots[index].batteryLevel = level }
        if let index = overflow.firstIndex(where: { $0.controllerID == id }) { overflow[index].batteryLevel = level }
    }

    private mutating func fill(_ index: Int, id: String, name: String?, kind: ControllerKind, battery: Float?) {
        slots[index] = ControllerSlotInfo(
            slot: index, controllerID: id, name: name, kind: kind, batteryLevel: battery, isConnected: true
        )
    }
}

/// Live `GCController` observer that keeps `ControllerSlotAssigner` in sync and stamps each pad's
/// `playerIndex` (so the controller's own player LEDs match `P1`...`P4`).
@MainActor
public final class MultiControllerSlotManager: ObservableObject {
    @Published public private(set) var assigner = ControllerSlotAssigner()

    public var slots: [ControllerSlotInfo] { assigner.slots }
    public var overflow: [ControllerSlotInfo] { assigner.overflow }
    public var connectedPhysicalCount: Int { assigner.connectedPhysicalCount }

    private var controllers: [String: GCController] = [:]
    private var observers: [NSObjectProtocol] = []
    private var batteryTimer: Timer?

    public init(observe: Bool = true) {
        guard observe else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
                guard let controller = note.object as? GCController else { return }
                MainActor.assumeIsolated { self?.attach(controller) }
            },
            center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
                guard let controller = note.object as? GCController else { return }
                MainActor.assumeIsolated { self?.detach(controller) }
            },
        ]
        GCController.controllers().forEach(attach)
        // GameController posts no battery-change notification, so poll gently.
        batteryTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshBatteries() }
        }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        batteryTimer?.invalidate()
    }

    /// The `GCController` currently in a slot, for routing its input to that Xbox 360 user index.
    public func controller(inSlot index: Int) -> GCController? {
        guard assigner.slots.indices.contains(index), let id = assigner.slots[index].controllerID else { return nil }
        return controllers[id]
    }

    public func swap(_ a: Int, _ b: Int) {
        assigner.swap(a, b)
        applyPlayerIndices()
    }

    public func moveToP1(_ index: Int) { swap(index, 0) }

    public func forget(slot index: Int) { assigner.forget(slot: index) }

    /// Replaces the slot assigner state directly (used by SwiftUI previews and snapshot tests).
    public func setPreviewAssigner(_ newAssigner: ControllerSlotAssigner) {
        assigner = newAssigner
    }

    public func refreshBatteries() {
        for (id, controller) in controllers {
            assigner.updateBattery(id: id, level: controller.battery?.batteryLevel)
        }
    }

    private func attach(_ controller: GCController) {
        guard controller.extendedGamepad != nil || controller.microGamepad != nil else { return }
        let id = Self.identifier(controller)
        controllers[id] = controller
        assigner.connect(
            id: id,
            name: controller.vendorName,
            kind: .classify(name: controller.vendorName, productCategory: controller.productCategory),
            batteryLevel: controller.battery?.batteryLevel
        )
        applyPlayerIndices()
    }

    private func detach(_ controller: GCController) {
        let id = Self.identifier(controller)
        controllers[id] = nil
        assigner.disconnect(id: id)
        applyPlayerIndices()
    }

    private func applyPlayerIndices() {
        let indices: [GCControllerPlayerIndex] = [.index1, .index2, .index3, .index4]
        for slot in assigner.slots {
            if let id = slot.controllerID { controllers[id]?.playerIndex = indices[slot.slot] }
        }
        for waiting in assigner.overflow {
            if let id = waiting.controllerID { controllers[id]?.playerIndex = .indexUnset }
        }
    }

    // shortcut: object identity, GameController exposes no persistent id; the assigner's same-name
    // adoption covers pads that wake as a new object.
    private static func identifier(_ controller: GCController) -> String {
        String(describing: ObjectIdentifier(controller))
    }
}
