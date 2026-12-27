import SwiftUI

/// アプリのエントリーポイント
@main
struct PDFBinderApp: App {
    @StateObject private var viewModel: MergeListViewModel
    @StateObject private var updater: AppUpdater

    init() {
        let viewModel = MergeListViewModel()
        _viewModel = StateObject(wrappedValue: viewModel)
        _updater = StateObject(wrappedValue: AppUpdater(viewModel: viewModel))
    }

    var body: some Scene {
        WindowGroup("PDF結合") {
            ContentView(viewModel: viewModel)
                .frame(minWidth: 900, minHeight: 560)
        }
        .defaultSize(width: 1080, height: 680)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("アップデートを確認…") {
                    updater.checkForUpdates()
                }
                .disabled(!updater.canCheckForUpdates)
            }

            CommandGroup(replacing: .newItem) {
                Button("ファイルを開く…") {
                    viewModel.presentOpenPanel()
                }
                .keyboardShortcut("o", modifiers: .command)
            }

            CommandGroup(replacing: .saveItem) {
                Button("PDFを作成…") {
                    viewModel.exportPDF()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(viewModel.items.isEmpty || viewModel.isExporting)
            }
        }
    }
}
