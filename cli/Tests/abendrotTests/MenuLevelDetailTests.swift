import Testing
import CoreGraphics
@testable import abendrot

/// Issue #38: `abendrot debug fullscreen` says, for each menu-level window, whether the app may
/// take it for a padded menu, and prints the WindowServer details that tell an alert raised to that
/// level from a menu.
@Suite("Menu-level window details in debug fullscreen (#38)")
struct MenuLevelDetailTests {
    private let alert = CGRect(x: 422, y: 180, width: 667, height: 461)

    @Test("A window that reports a radius is never taken for a padded menu")
    func roundedWindowIsNotAMenu() {
        let text = MenuLevelDetail.text(bounds: alert, radius: 16, tags: nil, shadow: nil)
        #expect(text == " padded menu: no (reports a radius)")
    }

    @Test("A window with no radius and no floating tag may be a padded menu")
    func unknownRadiusMayBeAMenu() {
        for radius: Double? in [nil, 0, .nan] {
            #expect(MenuLevelDetail.text(bounds: alert, radius: radius, tags: nil, shadow: nil)
                == " padded menu: possible")
        }
        // A real context menu's tags on macOS 26.7.3: no floating tag.
        #expect(MenuLevelDetail.text(bounds: alert, radius: nil, tags: 0x41_400f_2c80, shadow: nil)
            == " tags 0x41400f2c80 padded menu: possible")
    }

    @Test("A window its app raised is never taken for a padded menu, as in the app")
    func raisedWindowIsNotAMenu() {
        // LuLu's alert on macOS 27.2.1, as the reporter's 1.1.20 printed it: the floating tag is set.
        let shadow = CGRect(x: alert.minX - 56, y: alert.minY - 38, width: alert.width + 112, height: alert.height + 112)
        let text = MenuLevelDetail.text(bounds: alert, radius: 0, tags: 0x2001_004c_2802, shadow: shadow)
        #expect(text == " tags 0x2001004c2802 shadow 56/38/56/74 padded menu: no (raised by its app)")
        // The floating tag alone decides; a reported radius is named first.
        #expect(MenuLevelDetail.text(bounds: alert, radius: nil, tags: 0x2, shadow: nil)
            == " tags 0x2 padded menu: no (raised by its app)")
        #expect(MenuLevelDetail.text(bounds: alert, radius: 16, tags: 0x2, shadow: nil)
            == " tags 0x2 padded menu: no (reports a radius)")
        // The document tag (bit 0) is not the floating tag.
        #expect(MenuLevelDetail.text(bounds: alert, radius: nil, tags: 0x1, shadow: nil)
            == " tags 0x1 padded menu: possible")
    }

    @Test("The reporter's macOS 27 Finder menus carry the floating tag and are still possible padded menus")
    func macOS27MenuIsAMenu() {
        // `x -37 y -41 352x372 radius 0 tags 0x1400d2082 shadow 0/0/0/0`, as 1.1.20 printed it.
        let menu = CGRect(x: -37, y: -41, width: 352, height: 372)
        #expect(MenuLevelDetail.text(bounds: menu, radius: 0, tags: 0x1_400d_2082, shadow: menu)
            == " tags 0x1400d2082 shadow 0/0/0/0 padded menu: possible")
        // The same window without bit 30 would be one its app raised.
        #expect(MenuLevelDetail.text(bounds: menu, radius: 0, tags: 0x1_000d_2082, shadow: menu)
            == " tags 0x1000d2082 shadow 0/0/0/0 padded menu: no (raised by its app)")
    }

    @Test("Tags print in hex and the shadow as how far it reaches past each edge")
    func tagsAndShadow() {
        // A titled window's shadow box on macOS 26.6, with tags that carry no floating tag.
        let shadow = CGRect(x: alert.minX - 34, y: alert.minY - 26, width: alert.width + 68, height: alert.height + 68)
        let text = MenuLevelDetail.text(bounds: alert, radius: 0, tags: 0x2001_004c_2000, shadow: shadow)
        #expect(text == " tags 0x2001004c2000 shadow 34/26/34/42 padded menu: possible")
    }

    @Test("A window without a WindowServer shadow says so, and a shadow inside the window prints negative")
    func missingAndInnerShadow() {
        let none = CGRect(x: alert.minX, y: alert.minY, width: 0, height: 0)
        #expect(MenuLevelDetail.text(bounds: alert, radius: nil, tags: 0, shadow: none)
            == " tags 0x0 shadow none padded menu: possible")
        let inner = alert.insetBy(dx: 40, dy: 30)
        #expect(MenuLevelDetail.text(bounds: alert, radius: nil, tags: nil, shadow: inner)
            == " shadow -40/-30/-40/-30 padded menu: possible")
    }
}
