// swift-tools-version:5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "Citadel",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "Citadel",
            targets: ["Citadel"]
        ),
    ],
    dependencies: [
        // .package(path: "/Users/joannisorlandos/git/joannis/swift-nio-ssh"),
        // NIOSSH 补丁（keepalive 请求原语、RSA 主机密钥算法别名注册、重协商期间缓冲通道写入
        // 与窗口增量回补——移植上游 PR #253/#257，ada6768；报文解析上限补帧开销余量，6dee5e3；
        // 子通道接收窗口改为最大包长 64 倍——移植上游 PR #245，bd4ddb0；按通道指定接收窗口的
        // SSHChildChannelOptions.targetWindowSize，PTY 通道借此用 512KB 小窗口，ea74eef）发布在
        // binggangu/nebula-ssh 仓库的 deps/swift-nio-ssh-keepalive 独立依赖分支
        //（无 Wellz26 fork 推送权限的既定绕行方案）。SwiftPM 以 URL 末段推导包标识，下方 package: 引用
        // 因此必须使用 "nebula-ssh" 而非清单名 "swift-nio-ssh"。
        .package(
            url: "https://github.com/binggangu/nebula-ssh.git",
            revision: "ea74eeffcfcdb7d2db0bd19b8f86044502d92dfe"
        ),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.0.0"),
        .package(url: "https://github.com/attaswift/BigInt.git", from: "5.2.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.3"),
        .package(url: "https://github.com/mtynior/ColorizeSwift.git", from: "1.5.0"),
    ],
    targets: [
        .target(name: "CCitadelBcrypt"),
        .target(
            name: "Citadel",
            dependencies: [
                .target(name: "CCitadelBcrypt"),
                .product(name: "NIOSSH", package: "nebula-ssh"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
                .product(name: "BigInt", package: "BigInt"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .executableTarget(
            name: "CitadelServerExample",
            dependencies: [
                "Citadel",
                .product(name: "ColorizeSwift", package: "ColorizeSwift")
            ]),
        .testTarget(
            name: "CitadelTests",
            dependencies: [
                "Citadel",
                .product(name: "NIOSSH", package: "nebula-ssh"),
                .product(name: "BigInt", package: "BigInt"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
    ]
)
