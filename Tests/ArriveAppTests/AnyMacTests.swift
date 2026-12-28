import CoreGraphics
import Testing
@testable import Arrive

/// Every size a MacBook with a notch offers in Displays settings. The notch
/// is about 185 points wide at the usual size and scales with the rest.
@MainActor struct AnyMacTests {
    @Test(arguments: [
        (1512, 982), (1024, 665), (1147, 745), (1352, 878), (1800, 1169),   // 14-inch Pro
        (1728, 1117), (1168, 755), (1312, 848), (1496, 967), (2056, 1329),  // 16-inch Pro
        (1470, 956), (1024, 666), (1280, 832), (1710, 1112),                // 13-inch Air
        (1710, 1107), (1920, 1243)                                          // 15-inch Air
    ])
    func theNotchFitsEveryMacBook(_ width: Int, _ height: Int) throws {
        let display = CGRect(x: 0, y: 0, width: width, height: height)
        for notch in [CGFloat(125), 160, 185, 220] {
            for top in [CGFloat(22), 32, 38, 44] {
                let side = (display.width - notch) / 2
                let left = CGRect(x: 0, y: display.maxY - top, width: side, height: top)
                let place = try #require(NotchPlacement(display: display, safeTop: top, left: left,
                                                        right: left.offsetBy(dx: side + notch, dy: 0)))
                #expect(display.contains(place.windowFrame) && display.contains(place.dropArea.windowFrame))
                #expect(place.windowFrame.width >= place.platformWidth && place.windowFrame.height >= top + NotchPeek.maximumHeight)
                #expect(place.windowFrame.width >= notch + NotchWings().width)
            }
        }
    }

    /// iMac, Mac mini, Mac Studio, older MacBooks and every external display.
    @Test func aDisplayWithoutANotchUsesTheMenuBar() {
        let display = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        #expect(NotchPlacement(display: display, safeTop: 0, left: nil, right: nil) == nil)
        #expect(NotchPlacement(display: display, safeTop: 32, left: nil, right: nil) == nil)
        let small = NotchPlacement.panelFrame(size: CGSize(width: 360, height: 900), anchor: CGRect(x: 1000, y: 743, width: 32, height: 1),
                                              display: CGRect(x: 0, y: 70, width: 1024, height: 673))
        #expect(small.minY >= 78 && small.maxX <= 1016 && small.maxY <= 743)
    }
}
