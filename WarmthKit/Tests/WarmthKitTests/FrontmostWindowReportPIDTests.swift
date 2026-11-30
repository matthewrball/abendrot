import Testing
import Foundation
@testable import WarmthKit

@Suite("Which app's windows the front-app report describes")
struct FrontmostWindowReportPIDTests {

    @Test("While Abendrot is in front, the report follows the app the popover names (#40)")
    func followsTheAppBehindAbendrot() {
        let own: pid_t = 100
        // Another app in front: its own windows.
        #expect(FrontmostAppMonitor.windowReportPID(frontmost: 200, ownPID: own, lastOther: 300) == 200)
        // Abendrot in front after a click in its popover: the app it was opened over.
        #expect(FrontmostAppMonitor.windowReportPID(frontmost: own, ownPID: own, lastOther: 200) == 200)
        // Abendrot in front with no earlier app: its own (no layer-0 window, so every display).
        #expect(FrontmostAppMonitor.windowReportPID(frontmost: own, ownPID: own, lastOther: nil) == own)
        // Nothing in front: no report.
        #expect(FrontmostAppMonitor.windowReportPID(frontmost: nil, ownPID: own, lastOther: 200) == nil)
    }
}
