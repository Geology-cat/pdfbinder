// swift-tools-version: 5.10
// PDFBinder: 画像・PDFを結合して1つのPDFを作成するmacOSアプリ

import PackageDescription

let package = Package(
    name: "PDFBinder",
    platforms: [
        .macOS(.v14)
    ],
    dependencies: [
        // アプリの自動更新。更新部品は安全に関わるため、版を固定して意図的に上げる
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1")
    ],
    targets: [
        .executableTarget(
            name: "PDFBinder",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/PDFBinder",
            linkerSettings: [
                // アプリバンドル内のFrameworksからSparkleを読み込む
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
        ),
        .testTarget(
            name: "PDFBinderTests",
            dependencies: ["PDFBinder"],
            path: "Tests/PDFBinderTests"
        )
    ]
)
