import SwiftUI

/// Dial colours of a sky frame, all from the dial spec.
extension DialSkyFrame {
    var ringAccent: Color { color(\.ring) }
    var track: Color { color(\.ringTrack) }
    var rim: Color { color(\.rim) }
    /// The glow around the dial face.
    var halo: Color { color(\.halo) }
    /// The cushion behind labels while the sky changes.
    var labelShadow: Color { DialSpec.transitionShadow.color }

    var digitInk: Color { ink(\.digits) }
    var labelInk: Color { ink(\.label) }
    /// The phase title of the compact faces takes the ring colour at night.
    var titleInk: Color { ink(\.label, night: \.ring) }
}
