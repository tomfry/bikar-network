import Foundation
import BikarWire

/// What the relay says about itself in every greeting: a volunteer node's card (`NodeRole.relay`) whose profile is the
/// game's card for a node (`PeerCard` with the role `node`, as `bikar node` and Bikar Server send).
public enum RelayCard {
    public static func card(name: String, network: String, identity: Identity) -> NodeCard {
        var c = PeerCard.observer(name: name, network: network, pow: identity.nonce)
        c.role = .node
        c.node = "relay"
        return NodeCard(role: .relay, network: network, app: c.app, pow: identity.nonce, profile: JSONWire.encode(c))
    }

    /// The name a relay goes by unless it's given one: like `bikar node`'s, with its key's short form.
    public static func defaultName(_ identity: Identity) -> String { "Bikar relay \(identity.shortID)" }
}
