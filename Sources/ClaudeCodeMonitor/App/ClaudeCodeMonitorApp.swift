import SwiftUI

@main
struct ClaudeCodeMonitorApp: App {
    @State private var store = MonitorStore()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environment(store)
        } label: {
            Image(systemName: "brain")
        }
        .menuBarExtraStyle(.window)

        // Settings 用独立 Window，不嵌在 MenuBarExtra(.window) 的 popover 里
        // 原因：popover 在任何 outside event（OS dialog / destructive button / 焦点切换）下都会关闭，
        // 导致 Settings sheet 内的 button action 触发不了。独立 Window 不受影响。
        Window("ClaudeCodeMonitor Settings", id: "ccm-settings") {
            SettingsView()
                .environment(store)
        }
        .windowResizability(.contentSize)
    }
}
