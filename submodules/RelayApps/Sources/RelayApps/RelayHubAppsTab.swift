import Foundation
import UIKit
import Display
import RelayAppsCore

// The Hub's pull on the Apps grid (docs/relay-nav-activity-hub.md, §5.1): the same controller and threshold as the
// chat list's; the panel hangs from the tab's navigation bar, centred and at most 640 pt wide.
extension RelayAppsTabController {
    func makeHubPull(source: UIView) -> RelayHubPullController {
        return RelayHubPullController(source: source, geometry: { [weak self] in
            return self?.hubGeometry()
        })
    }

    func hubGeometry() -> (top: CGFloat, column: CGRect)? {
        guard self.isViewLoaded, self.view.window != nil else {
            return nil
        }
        let frame = self.view.convert(self.view.bounds, to: nil)
        var top = frame.minY + self.view.safeAreaInsets.top + 44.0
        if let bar = self.navigationBar, bar.view.window != nil {
            top = bar.view.convert(bar.view.bounds, to: nil).maxY
        }
        let width = min(640.0, frame.width)
        return (top, CGRect(x: frame.minX + floor((frame.width - width) / 2.0), y: frame.minY, width: width, height: frame.height))
    }
}
