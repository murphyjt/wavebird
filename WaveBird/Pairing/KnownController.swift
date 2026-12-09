import Foundation

// Persisted record of a controller WaveBird has interacted with on this host.
// Keyed by NS2 serial (durable hardware ID) in the coordinator's dict.
// `isPaired == true` means an LTK exchange completed or the controller's flash
// already had this host's pairing entry when WaveBird saved it;
// `false` means WaveBird has only saved a profile preference for it.
struct KnownController: Codable, Sendable, Hashable {
    let serial: String
    let productID: UInt16
    // The canonical device type name (e.g. "Nintendo GameCube Controller").
    // Set from ControllerProfile.name when first recorded and never modified after;
    // shown as the "Device Type" row in the offline sheet.
    let displayName: String
    var localizedDisplayName: String {
        NSLocalizedString(displayName, comment: "Saved physical controller name")
    }
    var lastSeenAt: Date
    // CBPeripheral identifier we last saw this controller under on this host.
    // Lets the list dedupe offline ↔ live rows the moment the peripheral is
    // discovered, before the serial flash read lands and reveals the durable
    // hardware ID.
    var peripheralUUID: UUID? = nil
    // Per-serial preferred HID output mode ("Present as"). Lets the user
    // configure it from the offline sheet and have it apply on next connect.
    // Nil means "use the global default at .ready time".
    var preferredOutputModeID: String? = nil
    // Per-serial mapping-profile selection ("default.<modeID>" or a custom
    // profile's UUID string). Optional so pre-profiles blobs still decode.
    // When nil, preferredOutputModeID (the pre-profiles field, never rewritten
    // or removed — downgrades keep working) is interpreted as that mode's
    // default profile via resolvedProfileID.
    var preferredProfileID: String? = nil
    // True if an LTK exchange completed for this serial on this host, or if
    // the controller's flash already had this host's entry when first saved.
    // False if WaveBird has only saved a profile preference without pairing.
    var isPaired: Bool
    // True once the user chose "Don't Ask Again" on the pairing prompt for this
    // controller: maybePromptForPairing stays silent for it across launches.
    // Optional so records saved before this field existed still decode (the
    // whole dict decodes at once; a missing non-optional key would wipe it).
    // Cleared by forgetting the controller. nil/false both mean "may prompt".
    var suppressPairingPrompt: Bool? = nil

    // The profile selection to honor: the new field wins; the legacy mode
    // preference is read as its default profile (migration by interpretation).
    var resolvedProfileID: String? {
        preferredProfileID
            ?? preferredOutputModeID.map { MappingProfile.defaultProfileID(forModeID: $0) }
    }
}
