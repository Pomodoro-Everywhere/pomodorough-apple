import Foundation
import Testing
@testable import Pomodorough

@Suite("Brand palette")
struct BrandPaletteTests {
    private typealias RGB = (red: Double, green: Double, blue: Double)

    private static func same(_ theme: RGB, _ spec: DialColor) -> Bool {
        theme.red == spec.red && theme.green == spec.green && theme.blue == spec.blue
    }

    @Test func themeColoursAreTheSpecBrand() {
        #expect(Self.same(PomodoroughTheme.platformSRGB, DialSpec.brandPlatform))
        #expect(Self.same(PomodoroughTheme.platformDeepSRGB, DialSpec.brandPlatformDeep))
        #expect(Self.same(PomodoroughTheme.signalSRGB, DialSpec.brandSignal))
        #expect(Self.same(PomodoroughTheme.signalTextLightRGB, DialSpec.brandSignalDeep))
        #expect(Self.same(PomodoroughTheme.ticketSRGB, DialSpec.brandTicket))
        #expect(Self.same(PomodoroughTheme.mintSRGB, DialSpec.brandMint))
        #expect(Self.same(PomodoroughTheme.skySRGB, DialSpec.brandSky))
        #expect(Self.same(PomodoroughTheme.porcelainSRGB, DialSpec.brandPorcelain))
        #expect(Self.same(PomodoroughTheme.steelSRGB, DialSpec.brandSteel))
        #expect(Self.same(PomodoroughTheme.dangerSRGB, DialSpec.brandDanger))
    }

    @Test func darkSignalTextStaysReadableOnTheSky() {
        let text = PomodoroughTheme.signalTextLightRGB
        let sky = PomodoroughTheme.skySRGB
        let ratio = PomodoroughTheme.contrastRatio(
            lighter: PomodoroughTheme.relativeLuminance(red: sky.red, green: sky.green, blue: sky.blue),
            darker: PomodoroughTheme.relativeLuminance(red: text.red, green: text.green, blue: text.blue)
        )
        #expect(ratio >= 4.5)
    }
}
