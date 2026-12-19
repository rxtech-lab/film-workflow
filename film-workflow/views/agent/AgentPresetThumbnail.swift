import SwiftUI

/// Tiny cover illustrations drawn on a 100-point square so the picker and
/// selected thumbnails share one design, at any backing scale.
struct AgentPresetThumbnail: View {
    let preset: AgentPreset

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 100, y: size.height / 100)
            let art = PresetArt(context: context)
            switch preset.category {
            case .music: art.music(preset.id)
            case .remotion: art.remotion(preset.id)
            case .style: art.style(preset.id)
            case .threeD: art.threeD(preset.id)
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

private struct PresetArt {
    let context: GraphicsContext
    typealias Point = (CGFloat, CGFloat)
    typealias Ink = UInt32
    let white: Ink = 0xffffff
    let black: Ink = 0x10101c

    func music(_ id: String) {
        switch id {
        case "music-01": // Neon Drive
            sky(0x200c54, 0xfa2685)
            disc(50, 42, 29, 0xffbd59)
            for y in stride(from: CGFloat(35), to: 62, by: 6) { box(20, y, 60, 2, 0xf83782) }
            grid(0x211541, 0x55deff)
            polygon([(39, 60), (61, 60), (90, 100), (10, 100)], 0x160f2c)
            line([(50, 65), (50, 100)], 0xf88dde, 3)
        case "music-02": // Vinyl Rain
            sky(0x52c2d5, 0x354183)
            for x in stride(from: CGFloat(-10), to: 135, by: 10) { line([(x, 0), (x - 33, 100)], 0x9cf8f8, 1.5) }
            disc(50, 50, 39, black)
            for r in [23, 29, 34] as [CGFloat] { ring(50, 50, r, 0x494768, 1.5) }
            disc(50, 50, 15, 0xff967c)
            disc(50, 50, 4, black)
            line([(87, 12), (85, 41), (71, 56)], white, 4)
        case "music-03": // Velvet Jazz
            sky(0x291336, 0xab3055)
            for y in stride(from: CGFloat(30), through: 70, by: 10) { line([(0, y + 15), (100, y - 15)], 0xd86b5e, 2) }
            symbol("music.quarternote.3", 65, 0xffdf9c)
        case "music-04": // First Light
            sky(0xf49375, 0xffeaab)
            disc(50, 47, 28, 0xfff5c8)
            box(0, 58, 100, 42, white)
            for x in stride(from: CGFloat(10), to: 100, by: 20) {
                box(x, 58, 1.5, 42, 0x503559)
                if x != 50 { box(x - 4, 58, 10, 26, 0x503559) }
            }
        case "music-05": // Tidal Drift
            sky(0x0c4e80, 0x7bd0c6)
            disc(62, 28, 13, 0xecfeea)
            waves([0x8af0e0, 0x33acae, 0x095d82, 0x022b55])
        case "music-06":
            sky(0xd32734, 0xfc8742)
            rays(50, 50, 0xffb858)
            symbol("horn.fill", 54, 0x601433)
        case "music-07":
            sky(0xa03338, 0xffbe6c)
            disc(76, 28, 14, 0xffdfa4)
            waves([0x85373d, 0x502337, 0x35152c])
            symbol("guitars.fill", 60, 0xffeab9)
        case "music-08": // Disco Orbit
            sky(0x2f155b, 0xb23db1)
            stars()
            disc(50, 50, 33, 0x7243d4)
            for i in 0..<36 {
                let x = CGFloat(i % 6) * 10 + 20, y = CGFloat(i / 6) * 10 + 20
                if hypot(x - 45, y - 45) < 32 {
                    box(x, y, 9, 9, [0xb494f3, 0x6cdcfa, 0xffcfff, 0x8463ed, white][i % 5])
                }
            }
            sparkle(26, 28, 16, white)
            sparkle(71, 68, 11, white)
        case "music-09":
            sky(0x28172f, 0x891c31)
            for x in stride(from: CGFloat(30), through: 70, by: 10) {
                line([(x - 20, 100), (x + 20, 0)], 0xffdc9f, 2)
            }
            line([(5, 34), (95, 78)], 0x321229, 11)
            line([(5, 34), (95, 78)], 0xffb663, 5)
        case "music-10":
            sky(0x140d32, 0x4d136b)
            let beat: [Point] = [(0, 53), (26, 53), (40, 19), (54, 81), (68, 40), (77, 53), (100, 53)]
            line(beat, 0x8c1b96, 12)
            line(beat, 0xff67fc, 5)
        case "music-11":
            sky(0xffd374, 0xf47755)
            waves([0x99e1b5, 0x28b7ab, 0x036670])
            symbol("tree.fill", 55, 0x004852)
        case "music-12": // Tape Bloom
            sky(0xffd0bd, 0xe774a2)
            box(9, 23, 82, 55, 0x532f66, 6)
            box(15, 29, 70, 35, 0xffde9d, 4)
            box(15, 38, 70, 13, 0xff777a)
            box(23, 42, 54, 18, 0x532f66, 9)
            for x in [33, 67] as [CGFloat] { ring(x, 51, 5, 0xfff0cf, 4) }
        case "music-13":
            sky(0x13223d, 0x647684)
            polygon([(9, 100), (53, 0), (64, 0), (20, 100)], 0xd23839)
            symbol("bolt.fill", 67, white)
        case "music-14":
            sky(0x375e90, 0x9addde)
            stars()
            symbol("bell.fill", 48, 0xe3ffff)
            sparkle(74, 24, 13, white)
        case "music-15":
            sky(0x932e27, 0xf3a03b)
            for (x, y, r) in [(13, 60, 30), (80, 12, 37), (59, 61, 28)] as [(CGFloat, CGFloat, CGFloat)] {
                disc(x, y, r, 0x461d2b)
                disc(x, y, r - 5, 0xffd08a)
                ring(x, y, r - 11, 0xcc6836, 3)
            }
        case "music-16":
            sky(0x0a102b, 0x5c6cbf)
            stars()
            disc(50, 47, 31, 0xfff1cf)
            disc(63, 37, 29, 0x272e67)
            sparkle(62, 35, 14, 0xfff1cf)
        case "music-17":
            sky(0x210e47, 0x7833b9)
            line([(0, 68), (19, 68), (19, 37), (38, 37), (38, 68), (56, 68), (56, 23),
                  (76, 23), (76, 68), (100, 68)], 0x6cffbf, 8)
            box(25, 15, 9, 9, 0xffcf5e)
            box(80, 44, 9, 9, 0xffcf5e)
        case "music-18":
            sky(0x346947, 0xcace68)
            disc(35, 65, 25, 0xfff6cf)
            ring(35, 65, 24, 0x45312a, 5)
            line([(37, 63), (82, 18)], 0x45312a, 10)
            line([(37, 63), (82, 18)], 0xffad54, 2)
            disc(82, 18, 8, 0x45312a)
        case "music-19":
            sky(0x121521, 0x3a1548)
            for r in [39, 29, 19] as [CGFloat] { ring(50, 50, r, 0x9f47d7, 4) }
            ball(50, 50, 14, 0xffccff, 0xc128f9)
        case "music-20":
            sky(0x46091f, 0xd63028)
            rays(50, 90, 0xf17736)
            symbol("star.fill", 58, 0xffdf81)
        default: symbol("music.note", 54, white)
        }
    }

    func remotion(_ id: String) {
        switch id {
        case "remotion-01":
            sky(0xff8148, 0xea314b)
            for x in stride(from: CGFloat(52), through: 122, by: 18) { line([(x - 60, 100), (x, 0)], 0xd5244e, 8) }
            type("Aa", 52, white)
        case "remotion-02":
            sky(0x72e4fc, 0x055a92)
            disc(23, 31, 11, white)
            polygon([(72, 0), (100, 0), (100, 100), (28, 100)], 0xf96545)
            disc(77, 69, 11, 0xffde80)
            line([(28, 100), (72, 0)], white, 5)
        case "remotion-03":
            sky(0x76baa5, 0xd5edac)
            line([(0, 25), (35, 15), (60, 42), (100, 50)], 0xf2f5cb, 14)
            line([(22, 100), (33, 47), (85, 0)], 0xf2f5cb, 10)
            line([(17, 69), (38, 30), (58, 61), (80, 24)], 0xb32d42, 5)
            for (x, y) in [(17, 69), (80, 24)] as [Point] {
                disc(x, y, 10, 0xb32d42)
                disc(x, y, 4, white)
            }
        case "remotion-04":
            sky(0x056867, 0x103648)
            type("42", 51, 0x92ffbe)
            line([(41, 19), (50, 11), (59, 19)], 0x92ffbe, 4)
        case "remotion-05":
            sky(0x447fa8, 0x372957)
            disc(64, 34, 14, 0x171f43)
            disc(64, 81, 30, 0x171f43)
            box(0, 57, 78, 24, 0x037ed7)
            box(9, 63, 49, 5, white)
            box(9, 72, 32, 3, 0x7efaff)
        case "remotion-06":
            sky(0x953782, 0x441574)
            for y in [22, 46, 70] as [CGFloat] {
                box(13, y, 31, 8, 0xcf8ccc, 4)
                box(52, y, 35, 8, 0xcf8ccc, 4)
            }
            box(8, 39, 48, 22, 0xffd36a, 9)
            box(13, 46, 36, 8, 0x692e70, 4)
        case "remotion-07":
            sky(0xffc76a, 0xea6853)
            polygon([(10, 25), (63, 10), (83, 72), (29, 87)], 0x713444)
            polygon([(32, 13), (91, 25), (78, 91), (18, 79)], white)
            polygon([(36, 20), (84, 30), (76, 72), (27, 62)], 0x46bed0)
            disc(67, 41, 7, 0xffed93)
            polygon([(27, 62), (47, 41), (76, 72)], 0x175278)
        case "remotion-08":
            sky(0x212b4a, 0x181437)
            box(14, 18, 74, 14, 0xff6458, 4)
            box(14, 43, 52, 14, 0xffc14b, 4)
            box(14, 68, 34, 14, 0x68e9db, 4)
        case "remotion-09":
            sky(0x003655, 0x010d24)
            let mark: [Point] = [(31, 73), (9, 73), (43, 17), (58, 17), (91, 73), (52, 73), (43, 57)]
            line(mark, 0x005d89, 12)
            line(mark, 0x41ffff, 4)
            sparkle(43, 57, 12, white)
        case "remotion-10":
            sky(0x0087de, 0x13214e)
            symbol("globe", 62, white)
            box(0, 62, 100, 20, 0xe01837)
            for x in stride(from: CGFloat(4), to: 100, by: 26) { box(x, 69, 21, 5, white) }
        case "remotion-11":
            sky(0xffc5a2, 0xf77661)
            disc(67, 26, 15, 0xfff2b7)
            waves([0xffdd82, 0xde5d41, 0xa12542, 0x552345])
        case "remotion-12":
            sky(0x102447, 0x473e87)
            for i in 0..<9 where i != 8 {
                let x = CGFloat(i % 3) * 27, y = CGFloat(i / 3) * 27
                box(x + 11, y + 11, 24, 24, [0xffffff, 0xa4f3fe, 0x56bbfc, 0x4066cf][i / 3 + i % 3], 3)
            }
        case "remotion-13":
            sky(0x251753, 0x49437a)
            disc(50, 50, 34, 0xffdc7e)
            symbol("cursorarrow", 46, black)
        case "remotion-14":
            sky(0x1c3747, 0x176575)
            line([(0, 50), (100, 50)], 0xffcb79, 4)
            for x in [18, 50, 82] as [CGFloat] {
                line([(x, 50), (x, x == 50 ? 77 : 23)], 0x96d1ca, 3)
                disc(x, 50, 8, 0xffcb79)
            }
        case "remotion-15":
            sky(0x223043, 0x121529)
            for i in 0..<5 {
                let x = CGFloat(2 - abs(i - 2)) * 11 + 12, y = CGFloat(i) * 14 + 18
                box(x, y, 23, 7, [0xdf87ff, 0x49debd, 0xffbd73][i % 3], 3)
                box(x + 28, y, 21, 7, 0xb2c8e0, 3)
            }
        case "remotion-16":
            sky(0x412974, 0x161b38)
            for (i, h) in [9, 21, 12, 28, 38, 20, 9, 18, 29, 16, 6].enumerated() {
                let x = CGFloat(i) * 9 + 5
                line([(x, 50 - CGFloat(h)), (x, 50 + CGFloat(h))], i < 6 ? 0xfe729f : 0x9588cc, 5)
            }
            box(53, 5, 2, 90, white)
        case "remotion-17":
            sky(0x383f4a, 0x232730)
            for x in [7, 52] as [CGFloat] { box(x, 20, 41, 60, black, 5) }
            type("08", 51, 0xffdfae)
            box(6, 49, 88, 3, 0x282331)
        case "remotion-18":
            sky(0x0e6c85, 0x102c54)
            line([(22, 71), (47, 31), (81, 31)], white, 3)
            ring(22, 71, 13, white, 2)
            disc(22, 71, 7, 0xffc661)
            box(45, 22, 45, 18, 0xffc661, 4)
        case "remotion-19":
            sky(0xfceecc, 0xd4b588)
            type("Ty", 47, 0x483229, .serif)
            box(82, 24, 3, 53, 0xa54539)
        case "remotion-20":
            sky(0x090919, 0x292838)
            for i in 0..<6 {
                let y = CGFloat(i) * 13 + 15
                box(14, y, 27, 5, 0xbcb7b0)
                box(49, y, i.isMultiple(of: 2) ? 37 : 25, 5, white)
            }
        default: symbol("film", 52, white)
        }
    }

    func style(_ id: String) {
        switch id {
        case "style-01":
            sky(0xf47938, 0xffe784)
            disc(57, 43, 24, 0xfff5b5)
            waves([0xf39330, 0xa64424, 0x572228])
        case "style-02":
            sky(0x747575, 0xe1e1db)
            for y in stride(from: CGFloat(-30), to: 110, by: 23) { line([(0, y), (100, y + 41)], 0x202224, 13) }
            disc(65, 46, 15, 0x090a0d)
            disc(65, 96, 39, 0x090a0d)
        case "style-03":
            sky(0xb1edd7, 0x78c8c7)
            disc(21, 18, 46, 0xffa8bd)
            disc(74, 70, 38, 0xffefc2)
            box(26, 26, 48, 48, 0xad91ed, 12)
        case "style-04":
            sky(0x0f0946, 0x9a208a)
            for (i, h) in [70, 45, 79, 39, 60, 25, 48].enumerated() {
                let x = CGFloat(i) * 15
                box(x, 100 - CGFloat(h), 15, 100, black)
                box(x, 100 - CGFloat(h), 4, CGFloat(h) * 0.75, i.isMultiple(of: 2) ? 0x34f5ff : 0xff2a9f)
            }
            box(5, 81, 56, 5, 0xff2a9f)
        case "style-05":
            sky(0xfff8e6, 0xf8ead9)
            for (x, y, ink) in [(32, 39, 0x3099a6), (67, 35, 0xe9506a), (51, 64, 0xf1b52b)] as [(CGFloat, CGFloat, Ink)] {
                for i in 0..<7 {
                    let angle = CGFloat(i) * 0.9
                    let center = CGPoint(x: x + cos(angle) * 8, y: y + sin(angle) * 8)
                    let area = CGRect(x: center.x - 20, y: center.y - 20, width: 40, height: 40)
                    context.fill(Path(ellipseIn: area), with: .color(color(ink).opacity(0.2)))
                }
            }
        case "style-06":
            sky(0x541939, 0xd3603b)
            box(13, 9, 74, 82, 0xf7c482, 6)
            type("8", 58, 0x862f35)
            for x in [3, 90] as [CGFloat] {
                for y in stride(from: CGFloat(5), to: 100, by: 20) { box(x, y, 7, 9, 0xffe8cb, 2) }
            }
        case "style-07":
            sky(0xf9f6ea, 0xb3cac1)
            for x in [23, 74, 49] as [CGFloat] {
                polygon([(x, x == 49 ? 12 : 35), (x + 24, 85), (x - 24, 85)], x == 49 ? 0x194543 : 0x618174)
            }
        case "style-08":
            sky(0xe9ca97, 0xfff3cd)
            disc(70, 26, 17, 0xdd3422)
            polygon([(0, 71), (43, 29), (92, 71)], 0x184466)
            polygon([(28, 44), (43, 29), (60, 44)], 0xfff3cd)
            waves([0xfff3cd, 0x407e96, 0x0f2c51])
        case "style-09":
            sky(0x6f8085, 0xbecccd)
            for x in stride(from: CGFloat(0), to: 100, by: 29) {
                polygon([(x, 100), (x, 78 - x * 0.7), (x + 19, 63 - x * 0.7), (x + 19, 100)], 0xe9dfc9)
                polygon([(x + 19, 100), (x + 19, 63 - x * 0.7), (x + 29, 71 - x * 0.7), (x + 29, 100)], 0x232428)
            }
        case "style-10":
            sky(0x9464de, 0xffbdb1)
            ball(50, 53, 43, 0xfffbde, 0xd178bc)
            sparkle(26, 28, 16, white)
            sparkle(72, 68, 11, white)
        case "style-11":
            sky(0xfa8d47, 0xffdc80)
            disc(73, 34, 19, 0xffe992)
            polygon([(0, 73), (21, 62), (24, 23), (43, 23), (46, 58), (62, 73), (100, 74),
                     (100, 100), (0, 100)], 0xad3b22)
            polygon([(24, 23), (24, 68), (0, 84), (0, 72), (15, 57)], 0x61242c)
        case "style-12":
            sky(0xffca0e, 0xffe140)
            for i in 0..<64 { disc(CGFloat(i % 8) * 14, CGFloat(i / 8) * 14, 3, 0xff491a) }
            sparkle(50, 50, 49, black)
            sparkle(50, 50, 38, 0x00baff)
        case "style-13":
            sky(0x065dac, 0x003271)
            for i in stride(from: CGFloat(0), to: 100, by: 10) {
                box(i, 0, 1, 100, 0x468ed0)
                box(0, i, 100, 1, 0x468ed0)
            }
            ring(50, 50, 32, white, 3)
            line([(17, 82), (50, 20), (83, 82), (17, 82)], white, 3)
        case "style-14":
            sky(0x82c8bf, 0xf5d9ae)
            ball(62, 39, 26, 0xffd475, 0xd15d1d)
            ball(32, 56, 26, 0xff9485, 0x99323d)
            ball(62, 67, 22, 0xbca0ee, 0x573776)
        case "style-15":
            sky(0x788793, 0x141d35)
            disc(64, 32, 19, 0xf4d7ae)
            polygon([(4, 100), (4, 51), (17, 32), (24, 49), (44, 8), (59, 49),
                     (73, 54), (84, 40), (95, 53), (95, 100)], black)
            polygon([(35, 87), (35, 64), (44, 49), (53, 64), (53, 87)], 0xffb63e)
        case "style-16":
            sky(0x8a1326, 0xfd8312)
            disc(50, 60, 40, 0xffbf28)
            box(0, 61, 100, 39, 0x281424)
            sparkle(68, 61, 22, 0xfff1ab)
            line([(4, 61), (96, 61)], 0xffe593, 2)
        case "style-17":
            sky(0x313444, 0x10121f)
            for y in stride(from: CGFloat(16), through: 100, by: 24) { line([(0, y + 12), (100, y - 24)], 0xe55622, 7) }
            symbol("camera.fill", 51, white)
            sparkle(78, 22, 17, white)
        case "style-18":
            sky(0xfff5cf, 0xd8cd9e)
            symbol("leaf.fill", 62, 0x365641)
        case "style-19":
            sky(0x7036ce, 0xff80d6)
            disc(52, 37, 23, 0xffc5e4)
            grid(0x5522b2, 0x56f7ff)
        case "style-20":
            sky(0x32a5df, 0xe9ffff)
            polygon([(0, 82), (32, 21), (66, 59), (92, 35), (100, 42), (100, 100), (0, 100)], white)
            polygon([(32, 21), (73, 68), (40, 100)], 0x1272bc)
            polygon([(0, 100), (92, 35), (67, 100)], 0x024380)
        default: symbol("paintpalette", 52, white)
        }
    }

    func threeD(_ id: String) {
        switch id {
        case "3d-01": // Product Orbit
            sky(0x121526, 0x5a428a)
            box(19, 72, 62, 28, 0x231936)
            oval(50, 72, 31, 8, 0xa295d3)
            box(34, 27, 32, 46, 0x7f4bc6, 7)
            box(34, 27, 8, 44, 0xe4bbff, 4)
            box(40, 17, 20, 10, white, 2)
            let orbit = Path(ellipseIn: CGRect(x: 6, y: 36, width: 88, height: 26))
            context.stroke(orbit.trimmedPath(from: 0, to: 0.65), with: .color(color(0x76faff)), lineWidth: 3)
            disc(89, 55, 5, white)
        case "3d-02": // Glass Prism
            sky(0xe5ecff, 0x9fa5e8)
            oval(47, 82, 35, 5, 0x8080bd)
            let spectrum: [Ink] = [0xff4456, 0xff9447, 0xffed5c, 0x42dc86, 0x3b88ff, 0xb454fb]
            for (i, ink) in spectrum.enumerated() {
                line([(54, 49), (100, 38 + CGFloat(i) * 7)], ink, 7)
            }
            polygon([(13, 73), (43, 15), (64, 73)], 0x7187cb)
            polygon([(43, 15), (77, 62), (64, 73)], 0xf2fbff)
            line([(0, 63), (27, 50), (57, 49)], white, 4)
            line([(13, 73), (43, 15), (64, 73), (13, 73)], 0xbcfcff, 3)
        case "3d-03": // Liquid Chrome
            sky(0x111624, 0x494559)
            let chrome = Gradient(colors: [0x616e85, white, 0x8ba4c4, 0x182134, 0x465577, white, 0x758296].map(color))
            let drop = Path { shape in
                shape.move(to: CGPoint(x: 30, y: 17))
                shape.addCurve(to: CGPoint(x: 85, y: 45), control1: CGPoint(x: 65, y: -1), control2: CGPoint(x: 49, y: 48))
                shape.addCurve(to: CGPoint(x: 40, y: 77), control1: CGPoint(x: 108, y: 55), control2: CGPoint(x: 74, y: 104))
                shape.addCurve(to: CGPoint(x: 30, y: 17), control1: CGPoint(x: 12, y: 54), control2: CGPoint(x: 6, y: 35))
            }
            context.fill(drop, with: .linearGradient(chrome, startPoint: CGPoint(x: 35, y: 12), endPoint: CGPoint(x: 60, y: 84)))
            ball(76, 24, 10, white, 0x273851)
            sparkle(32, 30, 10, white)
        case "3d-04": // Toy Town
            sky(0x75d1eb, 0xfff1aa)
            block(50, 54, 59, 9, 0x8eca65, 0x538964, 0x366671)
            line([(12, 38), (88, 70)], 0x55596f, 10)
            for (x, y) in [(62, 26), (32, 47)] as [Point] {
                block(x, y, 17, 16, 0xff775e, 0xffecb0, 0xdb954f)
                polygon([(x - 19, y), (x, y - 18), (x + 19, y), (x, y + 9)], 0xe33b36)
                box(x - 10, y + 8, 6, 11, 0x723644)
            }
            ball(16, 30, 9, 0xd6f669, 0x148261)
            box(61, 55, 14, 8, 0xffdc34, 3)
        case "3d-05": // Exploded View
            sky(0x16233b, 0x21486a)
            line([(50, 5), (50, 95)], white, 1.5)
            block(50, 70, 33, 8, 0x53cffc, 0x287fd2, 0x1658a3)
            block(50, 47, 33, 8, 0xffcc65, 0xe48136, 0xb14e2d)
            block(50, 24, 33, 8, 0xd2fcff, 0x53cffc, 0x287fd2)
            oval(50, 24, 10, 4, 0x1658a3)
        case "3d-06": // Marble Run
            sky(0xffecac, 0xef9445)
            let rail: [Point] = [(-5, 17), (55, 17), (72, 20), (79, 27), (75, 35), (24, 57),
                                 (17, 65), (21, 74), (33, 79), (105, 84)]
            line(rail, 0x185373, 20)
            line(rail, 0x7deaf2, 12)
            line(rail, 0x3199ce, 6)
            ball(46, 38, 16, 0xffb885, 0xb80023)
            disc(40, 31, 4, white)
        case "3d-07": // Wireframe
            sky(0x031b39, 0x086076)
            block(50, 33, 34, 39, 0x80fffc, 0x032d49, 0x11b1ba)
            for i in 0...4 {
                let dx = CGFloat(i) * 8.5, dy = CGFloat(i) * 9.75
                line([(16 + dx, 33 + dx * 0.5), (16 + dx, 72 + dx * 0.5)], 0x57faff, 1.5)
                line([(16, 33 + dy), (50, 50 + dy)], 0x57faff, 1.5)
            }
            line([(50, 9), (50, 95)], white, 3)
        case "3d-08": // Cloth Drop
            sky(0x4a172f, 0x130d20)
            oval(50, 83, 44, 8, 0x080611)
            disc(50, 41, 26, 0xff4c52)
            polygon([(24, 37), (76, 37), (92, 77), (75, 85), (50, 80), (32, 88), (7, 77)], 0xe3243d)
            polygon([(7, 77), (37, 30), (24, 83)], 0xff705d)
            polygon([(24, 83), (39, 45), (32, 88)], 0x7e1033)
            polygon([(48, 36), (61, 82), (41, 84)], 0xff6752)
            polygon([(58, 24), (75, 85), (92, 77)], 0x920926)
        case "3d-09": // Flythrough
            sky(0x28174d, 0x841858)
            rays(64, 43, 0x4b2053)
            for (x, y, r) in [(33, 59, 55), (48, 51, 34), (57, 46, 20), (62, 44, 11)] as [(CGFloat, CGFloat, CGFloat)] {
                ring(x, y, r, 0xdb5123, r * 0.18)
                ring(x, y, r, 0xffda63, r * 0.09)
            }
            disc(64, 43, 6, white)
        case "3d-10": // Particle Drift
            sky(0x051330, 0x362274)
            stars()
            for i in 0..<46 {
                let a = CGFloat(i) * 0.24, r = 4 + CGFloat(i)
                let x = cos(a) * r, y = sin(a) * r
                disc(50 + x, 50 + y * 0.65 - x * 0.4, 1 + r * 0.06, i.isMultiple(of: 3) ? 0xffa4ed : 0x56faff)
            }
            sparkle(50, 50, 12, white)
        case "3d-11": // Soft Forms
            sky(0xffdbad, 0xe896cc)
            let pink: [Point] = [(21, 72), (21, 43), (24, 33), (32, 27), (44, 27), (52, 34), (66, 68)]
            let blue: [Point] = [(35, 50), (44, 68), (52, 74), (67, 74), (77, 65), (79, 54), (79, 22)]
            line(pink, 0xc34b92, 24)
            line(pink, 0xffa4cf, 17)
            line(blue, 0x6666bc, 24)
            line(blue, 0x9feeff, 17)
        case "3d-12": // Planet Rise
            sky(0x090f36, 0x8b48b8)
            stars()
            disc(52, 62, 40, 0xffb584)
            ball(50, 66, 40, 0xaa4e9f, 0x170f39)
            polygon([(0, 44), (19, 64), (31, 58), (58, 78), (90, 51), (100, 59), (100, 100), (0, 100)], 0x170b2d)
            sparkle(76, 30, 11, white)
        case "3d-13": // Studio Spin
            sky(0xfff2cf, 0xe4b880)
            oval(50, 83, 26, 5, 0xba885e)
            block(50, 40, 19, 29, 0xffab60, 0xed613d, 0x96294d)
            let spin = Path(ellipseIn: CGRect(x: 8, y: 35, width: 84, height: 34))
            context.stroke(spin.trimmedPath(from: 0, to: 0.55), with: .color(color(black)), lineWidth: 4)
            polygon([(80, 52), (92, 41), (100, 56)], black)
        case "3d-14": // Voxel Woods
            sky(0x9ee0d9, 0xfffc97)
            block(50, 74, 62, 18, 0x9ec74b, 0x335f44, 0x163e3d)
            for (x, y) in [(29, 36), (73, 27), (56, 52)] as [Point] {
                block(x, y + 14, 6, 19, 0xbc8248, 0x88472c, 0x552e26)
                block(x, y, 18, 17, 0x99ea66, 0x32a358, 0x126553)
                block(x, y - 11, 10, 10, 0xcdf47d, 0x62c656, 0x228458)
            }
        case "3d-15": // Neon Loop
            sky(0x130d2d, 0x482079)
            grid(0x211344, 0x6c35b5)
            let loop: [Point] = (0...60).map { i in
                let angle = CGFloat(i) * .pi / 30
                return (50 + 38 * sin(angle), 47 + 18 * sin(2 * angle))
            }
            line(loop, 0x941dcb, 16)
            line(loop, 0xff4ae2, 9)
            line(loop, 0xfff1ff, 3)
            disc(81, 30, 6, 0x55ffff)
        case "3d-16": // Ice Melt
            sky(0x2389c8, 0xb1fdff)
            oval(52, 78, 43, 12, 0x3da3cd)
            oval(52, 76, 41, 11, white)
            block(47, 34, 32, 34, 0xe1fffd, 0x80edf5, 0x3da3ce)
            line([(21, 45), (21, 63), (32, 68)], white, 4)
            sparkle(74, 35, 14, white)
        case "3d-17": // Paper City
            sky(0xfba57a, 0xf9dfba)
            polygon([(0, 80), (62, 47), (100, 65), (100, 100), (0, 100)], 0xb76558)
            for (x, y, h) in [(71, 36, 25), (43, 17, 50), (19, 47, 30), (62, 58, 23)] as [(CGFloat, CGFloat, CGFloat)] {
                block(x, y, 15, h, 0xfff5d5, white, 0xceb2ae)
            }
        case "3d-18": // Crystal Cave
            sky(0x130e3d, 0x6f2099)
            for (x, y, lean) in [(50, 8, 0), (13, 31, 20), (87, 23, -22)] as [(CGFloat, CGFloat, CGFloat)] {
                let base = x + lean
                polygon([(x, y), (x - 12, y + 24), (base - 9, 87), (base, 94), (base + 10, 87), (x + 13, y + 24)], 0x7b49ff)
                polygon([(x, y), (x - 12, y + 24), (x, y + 31), (x + 13, y + 24)], 0xf397ff)
                polygon([(x - 12, y + 24), (x, y + 31), (base, 94), (base - 9, 87)], 0xc879ff)
            }
            sparkle(49, 37, 14, white)
        case "3d-19": // Sand Sculpt
            sky(0xb54036, 0xffe893)
            disc(72, 32, 17, 0xfff8b6)
            waves([0xfbc966, 0xe98633, 0xa23e28])
            polygon([(0, 70), (45, 41), (100, 72), (100, 100), (0, 100)], 0xffcc6d)
            polygon([(45, 41), (100, 72), (100, 100), (17, 100), (55, 70)], 0xb04627)
            for i in 0...3 {
                let y = CGFloat(i) * 6 + 75
                line([(0, y), (35, y - 19)], 0xe5933e, 2)
            }
        case "3d-20": // Gear Train
            sky(0x443a42, 0x171b28)
            gear(34, 59, 27, teeth: 12)
            gear(72, 26, 18, teeth: 8)
            gear(82, 69, 16, teeth: 7)
        default: symbol("cube.fill", 52, white)
        }
    }

    private func oval(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ ink: Ink) {
        let bounds = CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2)
        context.fill(Path(ellipseIn: bounds), with: .color(color(ink)))
    }

    private func block(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ h: CGFloat, _ top: Ink, _ left: Ink, _ right: Ink) {
        let middle = y + r / 2
        polygon([(x - r, y), (x, y - r / 2), (x + r, y), (x, middle)], top)
        polygon([(x - r, y), (x, middle), (x, middle + h), (x - r, y + h)], left)
        polygon([(x, middle), (x + r, y), (x + r, y + h), (x, middle + h)], right)
    }

    private func gear(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, teeth: Int) {
        let brass: Ink = 0xf6b652
        for i in 0..<teeth {
            let angle = CGFloat(i) * 2 * .pi / CGFloat(teeth)
            let dx = cos(angle) * radius, dy = sin(angle) * radius
            line([(x + dx * 0.8, y + dy * 0.8), (x + dx * 1.1, y + dy * 1.1)], brass, 7)
        }
        disc(x, y, radius, brass)
        ring(x, y, radius * 0.65, 0x914728, 4)
        disc(x, y, radius * 0.32, black)
    }

    private func color(_ ink: Ink) -> Color {
        Color(red: Double(ink >> 16) / 255, green: Double((ink >> 8) & 255) / 255, blue: Double(ink & 255) / 255)
    }

    private func sky(_ top: Ink, _ bottom: Ink) {
        let gradient = Gradient(colors: [color(top), color(bottom)])
        context.fill(Path(CGRect(x: 0, y: 0, width: 100, height: 100)),
                     with: .linearGradient(gradient, startPoint: .zero, endPoint: CGPoint(x: 0, y: 100)))
    }

    private func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ ink: Ink, _ radius: CGFloat = 0) {
        let rect = CGRect(x: x, y: y, width: width, height: height)
        context.fill(Path(roundedRect: rect, cornerRadius: radius), with: .color(color(ink)))
    }

    private func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
    }

    private func disc(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ ink: Ink) {
        context.fill(circle(x, y, radius), with: .color(color(ink)))
    }

    private func ring(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ ink: Ink, _ width: CGFloat) {
        context.stroke(circle(x, y, radius), with: .color(color(ink)), lineWidth: width)
    }

    private func ball(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ light: Ink, _ shadow: Ink) {
        let glow = Gradient(colors: [color(light), color(shadow)])
        let origin = CGPoint(x: x - radius * 0.35, y: y - radius * 0.45)
        context.fill(circle(x, y, radius), with: .radialGradient(glow, center: origin, startRadius: 0, endRadius: radius * 1.5))
    }

    private func path(_ points: [Point]) -> Path {
        Path { path in
            path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
        }
    }

    private func polygon(_ points: [Point], _ ink: Ink) {
        context.fill(path(points), with: .color(color(ink)))
    }

    private func line(_ points: [Point], _ ink: Ink, _ width: CGFloat) {
        context.stroke(path(points), with: .color(color(ink)),
                       style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
    }

    private func type(_ label: String, _ size: CGFloat, _ ink: Ink, _ design: Font.Design = .rounded) {
        let text = Text(verbatim: label).font(.system(size: size, weight: .bold, design: design)).foregroundStyle(color(ink))
        context.draw(text, at: CGPoint(x: 50, y: 50))
    }

    private func symbol(_ name: String, _ size: CGFloat, _ ink: Ink) {
        let icon = Text(Image(systemName: name)).font(.system(size: size)).foregroundStyle(color(ink))
        context.draw(icon, at: CGPoint(x: 50, y: 50))
    }

    private func stars() {
        for i in 0..<30 {
            disc(CGFloat((i * 37 + 13) % 100), CGFloat((i * i * 7 + 17) % 97), i.isMultiple(of: 3) ? 1.7 : 1, white)
        }
    }

    private func sparkle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ ink: Ink) {
        let r = radius * 0.24
        polygon([(x, y - radius), (x + r, y - r), (x + radius, y), (x + r, y + r),
                 (x, y + radius), (x - r, y + r), (x - radius, y), (x - r, y - r)], ink)
    }

    private func rays(_ x: CGFloat, _ y: CGFloat, _ ink: Ink) {
        for i in 0..<12 {
            let angle = CGFloat(i) * .pi / 6
            polygon([(x, y), (x + 150 * cos(angle), y + 150 * sin(angle)),
                     (x + 150 * cos(angle + 0.2), y + 150 * sin(angle + 0.2))], ink)
        }
    }

    private func grid(_ ground: Ink, _ lines: Ink) {
        box(0, 60, 100, 40, ground)
        for i in -4...4 {
            let offset = CGFloat(i)
            line([(50 + offset * 12, 60), (50 + offset * 32, 100)], lines, 1.5)
        }
        for y in [60, 65, 73, 85, 100] as [CGFloat] { line([(0, y), (100, y)], lines, 1.5) }
    }

    private func waves(_ colors: [Ink]) {
        for (i, ink) in colors.enumerated() {
            let y = 95 - CGFloat(colors.count - i) * 12
            let swing: CGFloat = i.isMultiple(of: 2) ? 29 : -29
            var wave = Path()
            wave.move(to: CGPoint(x: 0, y: y))
            wave.addCurve(to: CGPoint(x: 100, y: y), control1: CGPoint(x: 35, y: y + swing),
                          control2: CGPoint(x: 65, y: y - swing))
            wave.addLine(to: CGPoint(x: 100, y: 100))
            wave.addLine(to: CGPoint(x: 0, y: 100))
            context.fill(wave, with: .color(color(ink)))
        }
    }
}
