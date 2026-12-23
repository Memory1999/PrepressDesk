import AppKit
import Darwin
import SwiftUI
import UserNotifications

@main
struct PrepressDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = LibraryStore()

    init() {
        if CommandLine.arguments.contains("--self-check") {
            Self.performSelfCheck()
        }
    }

    var body: some Scene {
        WindowGroup(id: "main") {
                LaunchGate()
                .environmentObject(store)
                .frame(minWidth: 1020, minHeight: 640)
        }
        .defaultSize(width: 1180, height: 760)
        .windowResizability(.contentMinSize)
        .commands {
            PrepressCommands(store: store)
        }

        WindowGroup(id: "job", for: UUID.self) { $jobID in
            if let jobID {
                JobWindowView(jobID: jobID)
                    .environmentObject(store)
            } else {
                Text("工单已不存在")
                    .frame(width: 400, height: 300)
            }
        }
        .defaultSize(width: 940, height: 700)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarJobs(store: store)
        } label: {
            MenuBarLabel(store: store)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environmentObject(store)
        }
    }

    @MainActor
    private static func performSelfCheck() -> Never {
        let checker = LibraryStore()
        do {
            try checker.runSelfCheck()
            print("SELF_CHECK_OK")
            fflush(stdout)
            exit(0)
        } catch {
            print("SELF_CHECK_FAIL")
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            print(message)
            fflush(stdout)
            exit(1)
        }
    }
}

struct LaunchGate: View {
    @EnvironmentObject private var store: LibraryStore
    @State private var didRestore = false

    var body: some View {
        RootView()
            .onAppear {
                guard !didRestore else { return }
                didRestore = true
                AppContext.store = store
                store.restore()
            }
    }
}

@MainActor
enum AppContext {
    static weak var store: LibraryStore?
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            AppActivation.activate(tab: .incomplete)
            completionHandler()
        }
    }
}

@MainActor
enum AppActivation {
    static func activate(selecting jobID: UUID? = nil, tab: SidebarTab? = nil) {
        if let store = AppContext.store {
            if jobID != nil || tab != nil {
                store.searchText = ""
            }
            if let tab {
                store.sidebarTab = tab
            }
            if let jobID {
                store.selectedJobID = jobID
            }
        }
        NSApp.activate()
        let visible = NSApp.windows.filter { $0.canBecomeMain && $0.isVisible }
        visible.max { $0.frame.width < $1.frame.width }?.makeKeyAndOrderFront(nil)
    }
}

private struct PrepressCommands: Commands {
    @ObservedObject var store: LibraryStore

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("新建工单") {
                store.requestNewJob()
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(store.libraryURL == nil)
        }
        CommandMenu("工单") {
            Button("搜索") {
                store.requestFocusSearch()
            }
            .keyboardShortcut("f", modifiers: .command)
            Button("在访达中显示工单文件夹") {
                store.revealSelectedJob()
            }
            .keyboardShortcut("f", modifiers: [.command, .option])
            .disabled(store.selectedJobID == nil)
            Button("扫描磁盘更新") {
                Task { await store.resyncFromDiskInBackground() }
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(store.libraryURL == nil)
            Button("撤销移除文件") {
                do {
                    try store.undoLastRemoval()
                } catch {
                    store.loadError = "撤销失败：\(error.localizedDescription)"
                }
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!store.canUndoRemoval)
        }
    }
}

struct MenuBarLabel: View {
    @ObservedObject var store: LibraryStore

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "square.stack.3d.up")
            if store.todayJobs.count > 0 {
                Text("\(store.todayJobs.count)")
            }
        }
        .accessibilityLabel(accessibilityName)
    }

    private var accessibilityName: String {
        let count = store.todayJobs.count
        if count == 0 { return "印前台" }
        return "印前台，\(count) 单今天要处理"
    }
}

struct MenuBarJobs: View {
    @ObservedObject var store: LibraryStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.libraryURL == nil {
                Text("还没有选择库文件夹")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            } else if store.todayJobs.isEmpty {
                Text("今天没有要处理的工单")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            } else {
                ForEach(Array(store.todayJobs.prefix(8))) { job in
                    Button {
                        openJob(job.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(job.title.isEmpty ? (job.shortLabel.isEmpty ? job.customer : job.shortLabel) : job.title)
                                    .lineLimit(1)
                                if job.isRush {
                                    Text("加急")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.orange)
                                }
                            }
                            Text([job.customer, job.orderNumber].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if job.waiveDieLine || job.waiveProcess {
                                Text([job.waiveDieLine ? "不做刀线" : nil, job.waiveProcess ? "不做工艺" : nil].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            Button("打开印前台") {
                openJob(nil)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(12)
        .frame(width: 300)
    }

    private func openJob(_ jobID: UUID?) {
        AppActivation.activate(selecting: jobID, tab: jobID == nil ? nil : .today)
        let visibleMain = NSApp.windows.contains { $0.canBecomeMain && $0.isVisible }
        if !visibleMain {
            openWindow(id: "main")
        }
    }
}
