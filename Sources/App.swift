import AppKit
import SwiftUI

/// 处理应用级外部文件打开事件与 Dock 菜单。
@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        ExternalFileRouter.shared.handleIncoming(urls)
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu(title: "3Dview")

        let openItem = NSMenuItem(title: "打开三维模型…", action: #selector(openFromDock), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let recent = ExternalFileRouter.shared.recentURLs
        if !recent.isEmpty {
            menu.addItem(.separator())
            let header = NSMenuItem(title: "最近打开的模型", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            for url in recent.prefix(5) {
                let entry = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecentFromDock(_:)), keyEquivalent: "")
                entry.target = self
                entry.representedObject = url
                menu.addItem(entry)
            }
        }
        return menu
    }

    @objc private func openFromDock() {
        ExternalFileRouter.shared.openFromDockOrMenu()
    }

    @objc private func openRecentFromDock(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        ExternalFileRouter.shared.handleIncoming([url])
    }
}

/// 3Dview 原生 macOS 26 液态玻璃应用入口，支持多窗口、标准菜单栏与系统偏好设置。
@main
struct ThreeDViewApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @FocusedValue(\.workspaceModel) private var activeModel
    @Environment(\.undoManager) private var undoManager

    var body: some Scene {
        WindowGroup("3Dview") {
            WorkspaceView()
                .frame(minWidth: 820, minHeight: 520)
        }
        .defaultSize(width: 1240, height: 760)
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.disabled)
        .handlesExternalEvents(matching: Set<String>())
        .commands {
            AppCommands(activeModel: activeModel, undoManager: undoManager)
        }

        Settings {
            SettingsView()
        }
    }
}

private struct AppCommands: Commands {
    let activeModel: WorkspaceModel?
    let undoManager: UndoManager?

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("打开三维模型…") {
                if let activeModel {
                    activeModel.chooseFiles()
                } else {
                    ExternalFileRouter.shared.openFromDockOrMenu()
                }
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("快速查看") {
                activeModel?.triggerQuickLook()
            }
            .keyboardShortcut("y", modifiers: .command)
            .disabled(activeModel?.selectedItem == nil)

            Button("在 Finder 中显示") {
                if let url = activeModel?.selectedItem?.url {
                    activeModel?.revealInFinder(url)
                }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(activeModel?.selectedItem == nil)

            Divider()

            Button("清空模型列表") {
                activeModel?.clearAll(undoManager: undoManager)
            }
            .disabled(activeModel?.items.isEmpty ?? true)
        }

        CommandGroup(after: .pasteboard) {
            Divider()

            Button("复制模型尺寸") {
                activeModel?.copyDimensions()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(!(activeModel?.hasModel ?? false) || (activeModel?.formattedDimensions.isEmpty ?? true))

            Button("复制文件路径") {
                if let url = activeModel?.selectedItem?.url {
                    activeModel?.copyFilePath(url)
                }
            }
            .keyboardShortcut("c", modifiers: [.command, .option])
            .disabled(activeModel?.selectedItem == nil)

            Divider()

            Button("从列表移除当前模型") {
                if let id = activeModel?.selectedID {
                    activeModel?.removeItem(id, undoManager: undoManager)
                }
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(activeModel?.selectedID == nil)
        }

        CommandGroup(after: .toolbar) {
            Button(activeModel?.showsSidebar == true ? "隐藏模型文件栏" : "显示模型文件栏") {
                withAnimation(.spring(duration: 0.36, bounce: 0.14)) {
                    activeModel?.toggleSidebar()
                }
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
            .disabled(activeModel == nil)

            Button(activeModel?.showInspector == true ? "隐藏模型检视器" : "显示模型检视器") {
                activeModel?.toggleInspector()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(activeModel == nil)

            Button(activeModel?.isViewDockExpanded == true ? "收起标准视图栏" : "展开标准视图栏") {
                if let activeModel {
                    withAnimation(.spring(duration: 0.38, bounce: 0.16)) {
                        activeModel.isViewDockExpanded.toggle()
                    }
                }
            }
            .keyboardShortcut("v", modifiers: [.command, .shift])
            .disabled(!(activeModel?.hasModel ?? false))

            Divider()

            Button("适应窗口") {
                activeModel?.fit()
            }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(!(activeModel?.hasModel ?? false))

            Button("放大模型") {
                activeModel?.zoomIn()
            }
            .keyboardShortcut("=", modifiers: .command)
            .disabled(!(activeModel?.hasModel ?? false))

            Button("缩小模型") {
                activeModel?.zoomOut()
            }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(!(activeModel?.hasModel ?? false))

            Divider()

            Toggle("显示模型边线", isOn: Binding(
                get: { activeModel?.showsEdges ?? true },
                set: { _ in activeModel?.toggleEdges() }
            ))
            .keyboardShortcut("e", modifiers: .command)
            .disabled(!(activeModel?.hasEdges ?? false))

            Toggle("显示参考几何", isOn: Binding(
                get: { activeModel?.showsReferenceGeometry ?? false },
                set: { _ in activeModel?.toggleReferenceGeometry() }
            ))
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(!(activeModel?.hasReferenceGeometry ?? false))

            Divider()

            ForEach(StandardView.allCases) { view in
                Button(view.rawValue) {
                    activeModel?.setStandardView(view)
                }
                .keyboardShortcut(KeyEquivalent(Character(view.shortcutDigit)), modifiers: .command)
                .disabled(!(activeModel?.hasModel ?? false))
            }
        }
    }
}

/// 偏好设置窗口（⌘,）。
private struct SettingsView: View {
    @AppStorage(AppPreferenceKey.defaultShowsEdges) private var defaultShowsEdges = true
    @AppStorage(AppPreferenceKey.defaultShowReferences) private var defaultShowReferences = false
    @AppStorage(AppPreferenceKey.defaultBackdropStyle) private var defaultBackdropStyleRaw = ViewportBackdropStyle.automatic.rawValue
    @AppStorage(AppPreferenceKey.enableCameraAnimations) private var enableCameraAnimations = true

    var body: some View {
        Form {
            Section("渲染与视角默认项") {
                Toggle("默认显示模型几何边线", isOn: $defaultShowsEdges)
                Toggle("默认显示运动范围参考几何", isOn: $defaultShowReferences)
                Toggle("开启视角切换平滑弹簧动效", isOn: $enableCameraAnimations)

                Picker("默认影棚背景", selection: $defaultBackdropStyleRaw) {
                    ForEach(ViewportBackdropStyle.allCases) { style in
                        Text(style.displayName).tag(style.rawValue)
                    }
                }
            }

            Section("支持的三维格式") {
                Text("STEP / STP · IGES / IGS · BREP · GLB / glTF · OBJ · STL · DWG")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440, height: 240)
    }
}
