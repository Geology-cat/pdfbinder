import Combine
import Foundation
import Sparkle

/// GitHub Releasesで公開した新版を確認し、置き換えと再起動までを行うサービス
@MainActor
final class AppUpdater: NSObject, ObservableObject {
    /// 今すぐ更新を確認できるかどうか（確認中などはfalse）
    @Published private(set) var canCheckForUpdates = false

    private let viewModel: MergeListViewModel
    private var updater: SPUUpdater?
    private var pendingRelaunch: AnyCancellable?

    init(viewModel: MergeListViewModel, bundle: Bundle = .main) {
        self.viewModel = viewModel
        super.init()
        // swift buildで直接実行した場合など、更新の設定がない環境では何もしない
        guard Self.isConfigured(bundle) else { return }
        let userDriver = OneClickUserDriver(hostBundle: bundle, delegate: nil)
        userDriver.canRelaunchWithoutAsking = { [weak viewModel] in
            viewModel?.items.isEmpty ?? true
        }
        let updater = SPUUpdater(
            hostBundle: bundle,
            applicationBundle: bundle,
            userDriver: userDriver,
            delegate: self
        )
        self.updater = updater
        updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
        do {
            try updater.start()
        } catch {
            // 更新を確認できなくても、PDFの結合には影響しないため起動は続ける
            NSLog("自動更新を開始できませんでした: %@", error.localizedDescription)
        }
    }

    /// 配布用のアプリバンドルとして起動しているか
    static func isConfigured(_ bundle: Bundle) -> Bool {
        bundle.bundleIdentifier != nil
            && bundle.object(forInfoDictionaryKey: "SUFeedURL") is String
            && bundle.object(forInfoDictionaryKey: "SUPublicEDKey") is String
    }

    /// メニューから更新を確認する。最新版の場合もその旨を表示する
    func checkForUpdates() {
        updater?.checkForUpdates()
    }

    /// 書き出しが終わるのを待ってからactionを1回だけ実行する
    /// - Returns: 書き出し中で待つ必要がある場合はtrue
    private func postponeWhileExporting(_ action: @escaping () -> Void) -> Bool {
        guard viewModel.isExporting else { return false }
        pendingRelaunch = Self.run(action, whenFinished: viewModel.$isExporting)
        return true
    }

    /// 処理中を表す値が最初にfalseになった時点で、actionを1回だけ実行する
    static func run(
        _ action: @escaping () -> Void,
        whenFinished isBusy: some Publisher<Bool, Never>
    ) -> AnyCancellable {
        isBusy
            .filter { !$0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { _ in action() }
    }
}

/// 「アップデートをインストール」の1クリックで、再起動まで進める更新画面
///
/// Sparkleの標準画面はダウンロード後にもう一度確認を求める。ファイルを並べている途中なら
/// 再起動で一覧が消えるため、その場合だけ標準の確認を残す。
@MainActor
final class OneClickUserDriver: SPUStandardUserDriver {
    var canRelaunchWithoutAsking: () -> Bool = { false }

    override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if canRelaunchWithoutAsking() {
            reply(.install)
        } else {
            super.showReady(toInstallAndRelaunch: reply)
        }
    }
}

extension AppUpdater: SPUUpdaterDelegate {
    /// PDFの書き出し中は、完了するまで再起動を待たせる
    nonisolated func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        let handler = UncheckedBox(installHandler)
        return MainActor.assumeIsolated {
            postponeWhileExporting { handler.value() }
        }
    }
}
