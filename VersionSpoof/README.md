# libmedia_ext.dylib

源码为 [libmedia_ext.m](libmedia_ext.m)。仓库中的 `VersionSpoof.m` 是历史文件，不参与该动态库构建。目标环境为 iOS 16.2 arm64，最低部署版本为 iOS 14.0。

## 请求处理

- 启动时读取 `NSUserDefaults` 中的 `libmedia_ext.target_version`，无有效缓存时使用 `41.4.0` 和 `41409900`。版本码计算规则为主版本 × 1000000 + 次版本 × 100000 + 修订号 × 100 + 9900。
- 后台低优先级查询 Apple 中国区 lookup 接口，确认 `trackId` 和版本格式后缓存版本，供下次启动使用。本次运行保持启动时的版本快照。
- 在运行时检查方法签名，再替换 `TTHttpRequest` 的 `setURL:` 与 `setAllHTTPHeaderFields:`。URL 参数支持 `NSURL` 和 `NSString`；仅三个白名单路径及 `/service/2/app_alert_check/` 进入改写。查询参数 `version_code`、`app_version`、`update_version_code`、`manifest_version_code` 会被替换或补齐。其他查询片段和原始编码按 URL 字符串保留。
- 白名单请求的 `User-Agent` 中，`28.4.0` 改为目标版本。如果先设置请求头、后设置 URL，则在 `setURL:` 后尝试从 `allHTTPHeaderFields` 读取并修正现有头。没有可用的 URL/头读取方法时，安全跳过。
- 同时替换 `TTNetworkManager` 实例和类方法中的 `commonParams`、`getCommonParams`，只更新返回字典里已有的四个版本键。调用栈出现 `webcast`、`TTLive`、`LiveRoom`、`LiveStream` 或 `LiveSDK` 时保留原字典。
- 保留 `NSMutableURLRequest` 的 `initWithURL:cachePolicy:timeoutInterval:` 和 `setURL:` 兼容入口。对继承的方法，先在可变类上添加覆盖实现，避免修改 `NSURLRequest`。
- 路径包含 `/webcast/` 的 URL 不改写。公共参数阶段没有 URL 信息，且发布版调用栈可能没有符号，所以调用栈过滤无法单独证明直播接口完全不变；需要在目标设备上核对实际请求。

若目标类不存在、方法签名不同或 URL 无法读取，对应入口直接保留原行为。动态库没有自定义 Objective-C 类、界面拦截或全局版本读取替换。

## 编译

在 macOS Xcode 环境中运行：

```sh
cd VersionSpoof
./build.sh
```

构建脚本仅显式链接 Foundation，生成 iOS arm64 动态库并去除本地符号。此源文件使用手动引用计数，保证 C 函数形式的初始化方法转发保留原始对象所有权约定。

等价的手动命令：

```sh
xcrun --sdk iphoneos clang -arch arm64 -mios-version-min=14.0 -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" -fno-objc-arc -fblocks -O2 -dynamiclib -install_name '@executable_path/libmedia_ext.dylib' -framework Foundation libmedia_ext.m -o libmedia_ext.dylib
strip -x libmedia_ext.dylib
```

根目录的 `codemagic.yaml` 在 main 分支推送后运行 `VersionSpoof/build.sh`，并上传 dylib 和 SHA-256 校验文件。
