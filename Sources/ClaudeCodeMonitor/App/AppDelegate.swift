import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 关闭最后一个窗口（Settings）时不要退出 App — 我们是 LSUIElement 菜单栏 agent
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
