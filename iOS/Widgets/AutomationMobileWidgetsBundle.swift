import SwiftUI
import WidgetKit

@main
struct AutomationMobileWidgetsBundle: WidgetBundle {
    var body: some Widget {
        PinnedBotsWidget()
        TalkControlWidget()
        WalkControl()
        WalkActivityWidget()
    }
}
