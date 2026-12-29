// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PinyinX",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PinyinEngine", targets: ["PinyinEngine"]),
        .executable(name: "PinyinX", targets: ["PinyinX"]),
        .executable(name: "PinyinXCheck", targets: ["PinyinXCheck"]),
        .library(name: "PinyinUI", targets: ["PinyinUI"]),
        .executable(name: "PinyinXDemo", targets: ["PinyinXDemo"]),
        .executable(name: "PinyinXHelper", targets: ["PinyinXHelper"]),
    ],
    targets: [
        // 纯逻辑引擎，不依赖 UI 框架，方便命令行单测与后续扩展
        .target(
            name: "PinyinEngine",
            path: "Sources/PinyinEngine"
        ),
        // IMK 输入法插件，产出可执行文件后由 scripts/install.sh 组装成 .app
        .executableTarget(
            name: "PinyinX",
            dependencies: ["PinyinEngine", "PinyinUI"],
            path: "Sources/PinyinX",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("InputMethodKit"),
                .linkedFramework("Carbon"),
            ]
        ),
        // 引擎命令行检查工具（样例解码 + 延迟基准）
        .executableTarget(
            name: "PinyinXCheck",
            dependencies: ["PinyinEngine"],
            path: "Sources/PinyinXCheck"
        ),
        // 共享输入 UI 层：InputComposer（事件→会话）+ CandidatePanel（自绘候选窗）
        .target(
            name: "PinyinUI",
            dependencies: ["PinyinEngine"],
            path: "Sources/PinyinUI",
            linkerSettings: [
                .linkedFramework("AppKit"),
            ]
        ),
        // 独立演示 App：普通前台应用，验证完整打字体验
        .executableTarget(
            name: "PinyinXDemo",
            dependencies: ["PinyinEngine", "PinyinUI"],
            path: "Sources/PinyinXDemo",
            linkerSettings: [
                .linkedFramework("AppKit"),
            ]
        ),
        // 辅助输入 App：菜单栏常驻，靠辅助功能权限做全局按键拦截与文本注入（免证书）
        .executableTarget(
            name: "PinyinXHelper",
            dependencies: ["PinyinEngine", "PinyinUI"],
            path: "Sources/PinyinXHelper",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("ApplicationServices"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
