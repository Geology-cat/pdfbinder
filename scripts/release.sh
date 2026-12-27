#!/bin/zsh
set -euo pipefail

# 新版の配布物を作り、GitHub Releasesで公開する。
#
#   ./scripts/release.sh prepare   配布物と更新情報（appcast.xml）を dist/release に作る
#   ./scripts/release.sh publish   prepareで作った配布物を公開する
#
# 公開すると、利用中のアプリが最新リリースのappcast.xmlを読み、更新を案内する。
SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
REPOSITORY="Geology-cat/pdfbinder"
KEY_ACCOUNT="jp.pdfbinder.app"
INFO_PLIST="${PROJECT_DIR}/Resources/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${INFO_PLIST}")"
BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${INFO_PLIST}")"
PUBLIC_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "${INFO_PLIST}")"
TAG="v${VERSION}"
NOTES="${PROJECT_DIR}/Distribution/release-notes/${VERSION}.md"
RELEASE_DIR="${PROJECT_DIR}/dist/release/${TAG}"
ARCHIVE="PDFBinder-${VERSION}.zip"
SPARKLE_BIN="${PROJECT_DIR}/.build/universal/artifacts/sparkle/Sparkle/bin"

fail() {
    echo "中止: $1" >&2
    exit 1
}

require_clean_commit() {
    [[ -z "$(git status --porcelain)" ]] || fail "コミットしていない変更があります"
}

prepare() {
    [[ -f "${NOTES}" ]] || fail "更新内容の説明がありません: ${NOTES}"
    require_clean_commit

    # 番号が増えていないと、利用中のアプリは新版だと認識しない。
    local published
    published="$(curl -fsSL "https://github.com/${REPOSITORY}/releases/latest/download/appcast.xml" 2>/dev/null \
        | sed -n 's:.*<sparkle\:version>\([0-9]*\)</sparkle\:version>.*:\1:p' | head -1 || true)"
    if [[ -n "${published}" ]] && (( BUILD_NUMBER <= published )); then
        fail "CFBundleVersion（${BUILD_NUMBER}）を公開中の ${published} より大きくしてください"
    fi

    swift test
    "${SCRIPT_DIR}/build_dmg.sh"
    [[ "$("${SPARKLE_BIN}/generate_keys" --account "${KEY_ACCOUNT}" -p)" == "${PUBLIC_KEY}" ]] \
        || fail "キーチェーンの署名鍵がInfo.plistの公開鍵と一致しません"

    rm -rf "${RELEASE_DIR}"
    mkdir -p "${RELEASE_DIR}"
    ditto -c -k --sequesterRsrc --keepParent "${PROJECT_DIR}/dist/PDFBinder.app" "${RELEASE_DIR}/${ARCHIVE}"
    ditto "${NOTES}" "${RELEASE_DIR}/PDFBinder-${VERSION}.md"
    "${SPARKLE_BIN}/generate_appcast" \
        --account "${KEY_ACCOUNT}" \
        --download-url-prefix "https://github.com/${REPOSITORY}/releases/download/${TAG}/" \
        --link "https://github.com/${REPOSITORY}/releases/latest" \
        --embed-release-notes \
        "${RELEASE_DIR}"
    grep -q 'sparkle:edSignature=' "${RELEASE_DIR}/appcast.xml" || fail "appcast.xmlに署名がありません"

    ditto "${PROJECT_DIR}/dist/PDFBinder-${VERSION}.dmg" "${RELEASE_DIR}/PDFBinder-${VERSION}.dmg"
    ditto "${PROJECT_DIR}/dist/PDFBinder-${VERSION}.dmg.sha256" "${RELEASE_DIR}/PDFBinder-${VERSION}.dmg.sha256"
    git rev-parse HEAD > "${RELEASE_DIR}/commit.txt"
    echo "準備完了: ${RELEASE_DIR}"
}

publish() {
    require_clean_commit
    [[ -f "${RELEASE_DIR}/appcast.xml" ]] || fail "先に ./scripts/release.sh prepare を実行してください"
    local commit
    commit="$(git rev-parse HEAD)"
    [[ "$(< "${RELEASE_DIR}/commit.txt")" == "${commit}" ]] || fail "配布物を作った後にコミットが変わっています"
    git fetch --quiet origin main
    [[ "$(git rev-parse origin/main)" == "${commit}" ]] || fail "このコミットがGitHubのmainにありません"

    # すべてのファイルがそろうまで下書きにし、途中の状態を利用者に見せない。
    gh release create "${TAG}" \
        --repo "${REPOSITORY}" --target "${commit}" --draft \
        --title "PDFBinder ${VERSION}" --notes-file "${NOTES}" \
        "${RELEASE_DIR}/PDFBinder-${VERSION}.dmg" \
        "${RELEASE_DIR}/PDFBinder-${VERSION}.dmg.sha256" \
        "${RELEASE_DIR}/${ARCHIVE}" \
        "${RELEASE_DIR}/appcast.xml"
    gh release edit "${TAG}" --repo "${REPOSITORY}" --draft=false --latest
    echo "公開完了: https://github.com/${REPOSITORY}/releases/tag/${TAG}"
}

cd "${PROJECT_DIR}"
case "${1:-}" in
    prepare) prepare ;;
    publish) publish ;;
    *) fail "prepare または publish を指定してください" ;;
esac
