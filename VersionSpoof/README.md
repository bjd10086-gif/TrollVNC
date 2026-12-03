# libmedia_ext.dylib

当前源码为 [libmedia_ext.m](libmedia_ext.m)。`VersionSpoof.m` 是历史文件，不参与当前构建。目标环境为 iOS 16.2 arm64，最低部署版本为 iOS 14.0。

## 行为

- 构造函数以静态 C 函数安装 `NSMutableURLRequest` 的 `setURL:` 方法替换。运行时安装仅使用 `objc_getClass`、`class_getInstanceMethod`、`method_setImplementation`。
- 在 `setURL:` 入口检查 URL 路径。`/webcast/` 直接调用原方法；仅包含 `/passport/`、`/app_alert_check/` 或 `/check_version/` 的路径进入查询参数处理。
- 启动时从 `NSUserDefaults` 的 `libmedia_ext.target_version` 读取缓存版本；没有有效缓存时使用 `41.4.0`，对应数字码 `41409900`。本次运行固定使用启动时的版本快照。
- 在后台低优先级队列异步查询 Apple lookup 接口；校验响应后仅缓存版本字符串，供下次启动使用。网络失败时静默沿用当前版本。
- 数字码按 `主版本 × 1000000 + 次版本 × 100000 + 修订号 × 100 + 9900` 计算，例如 `42.1.0 → 42109900`。
- 将命中路径中已有的 `version_code` 和 `app_version` 值改为当前版本，`update_version_code` 值改为对应数字码。重复键逐项处理；其他参数及其编码按 URL 原字符串保留。解析或重建失败时，使用原 URL。
- 不修改 `User-Agent` 请求头，不替换 `NSBundle` 的版本读取方法；客户端的全局版本读取保持原版行为。
- 不替换视图控制器方法。未调用该 `setURL:` 实现的请求不会经过本库。

## 编译

在 macOS Xcode 环境中运行：

```sh
cd VersionSpoof
./build.sh
```

产物为 `VersionSpoof/build/libmedia_ext.dylib`，仅包含 arm64 架构。脚本仅显式链接 Foundation，并在编译后执行 `strip -x`。

等价的手动命令：

```sh
xcrun --sdk iphoneos clang -arch arm64 -mios-version-min=14.0 -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" -fobjc-arc -fblocks -O2 -dynamiclib -install_name '@executable_path/libmedia_ext.dylib' -framework Foundation libmedia_ext.m -o libmedia_ext.dylib && strip -x libmedia_ext.dylib
```

仓库根目录的 `codemagic.yaml` 在 main 分支推送时运行 `VersionSpoof/build.sh`，并上传 dylib 与 SHA-256 校验文件。
