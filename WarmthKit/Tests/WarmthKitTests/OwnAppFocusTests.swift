import Testing
import Foundation
@testable import WarmthKit

@Suite("A click in Abendrot's popover is not a focus change")
struct OwnAppFocusTests {

    @Test("Settings makes Abendrot count, the popover changes nothing, no key window ends it (#40)")
    func ownAppCounts() {
        for previously in [false, true] {
            #expect(FrontmostAppMonitor.ownAppCounts(key: .titled, previously: previously, popoverShown: false))
            #expect(!FrontmostAppMonitor.ownAppCounts(key: .none, previously: previously, popoverShown: false))
            #expect(FrontmostAppMonitor.ownAppCounts(
                key: .other, previously: previously, popoverShown: false) == previously)
        }
    }

    @Test("While the popover is shown, no key window changes whether Abendrot counts (#40)")
    func popoverShownChangesNothing() {
        for previously in [false, true] {
            for key: FrontmostAppMonitor.OwnKeyWindow in [.titled, .other, .none] {
                // A click in the popover can make Settings, behind the app in front, key again.
                #expect(FrontmostAppMonitor.ownAppCounts(
                    key: key, previously: previously, popoverShown: true) == previously)
            }
        }
    }

    @Test("While Abendrot is in front without counting, warmth follows the app the user was in (#40)")
    func effectiveFrontPID() {
        let own: pid_t = 100
        // Another app in front: that app, whatever Abendrot did before.
        #expect(FrontmostAppMonitor.effectiveFrontPID(frontmost: 200, ownPID: own, ownCounts: true, lastOther: 300) == 200)
        #expect(FrontmostAppMonitor.effectiveFrontPID(frontmost: 200, ownPID: own, ownCounts: false, lastOther: 300) == 200)
        // A click in the popover: the app it was opened over.
        #expect(FrontmostAppMonitor.effectiveFrontPID(frontmost: own, ownPID: own, ownCounts: false, lastOther: 200) == 200)
        // Settings is key: Abendrot itself, as before.
        #expect(FrontmostAppMonitor.effectiveFrontPID(frontmost: own, ownPID: own, ownCounts: true, lastOther: 200) == own)
        // No earlier app, or it has quit: Abendrot itself, as before.
        #expect(FrontmostAppMonitor.effectiveFrontPID(frontmost: own, ownPID: own, ownCounts: false, lastOther: nil) == own)
        // Nothing in front.
        #expect(FrontmostAppMonitor.effectiveFrontPID(frontmost: nil, ownPID: own, ownCounts: false, lastOther: 200) == nil)
    }
}
