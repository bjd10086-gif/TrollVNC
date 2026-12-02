# VersionSpoof

本地版本参数伪装 + 升级弹窗拦截的注入用 dylib（iOS 14+，非越狱，TrollFools 注入）。

纯 Objective-C Runtime（`objc/runtime.h` + `__attribute__((constructor))`），不使用 CydiaSubstrate / ElleKit / Logos，仅链接 `Foundation` 与 `UIKit`，单文件源码可直接 `clang` 编译。

## 编译

```bash
cd VersionSpoof
./build.sh
# 产物: build/VersionSpoof.dylib （arm64 + arm64e fat）
```

手动编译：

```bash
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
clang -arch arm64 -dynamiclib -fobjc-arc -O2 \
      -isysroot "$SDK" -mios-version-min=14.0 \
      -framework Foundation -framework UIKit \
      -install_name @executable_path/VersionSpoof.dylib \
      -o VersionSpoof.dylib VersionSpoof.m
```

## 配置项（写入宿主 App 的 NSUserDefaults 域）

| Key | 默认值 | 说明 |
| --- | --- | --- |
| `VSShortVersion` | `41.3.0` | 伪装 `CFBundleShortVersionString` |
| `VSBundleVersion` | `413001` | 伪装 `CFBundleVersion` |
| `VSUpdateCode` | `41309900` | 伪装 `update_version_code` |
| `VSEnabled` | `YES` | 总开关 |
| `VSBlockPopups` | `YES` | 弹窗拦截开关 |
| `VSExtraKeywords` | 空 | 追加拦截关键词，英文逗号分隔 |
| `VSVerboseLog` | `NO` | 输出 `NSLog` 调试日志 |

## 交互

三指双击屏幕任意位置 → 呼出设置面板，可实时修改三个版本参数、切换总开关 / 弹窗拦截、恢复默认值。

- URL / User-Agent / 请求头参数改写：**保存后立即生效**
- `CFBundle*` 版本号：App 启动时已缓存，**重启 App 后生效**

## 覆盖面

- `NSBundle`：`infoDictionary` / `objectForInfoDictionaryKey:` / `localizedInfoDictionary`
- 请求构造：`+[NSURLRequest requestWithURL:]` 及其 `cachePolicy:timeoutInterval:` 变体、`-initWithURL:` 系列、`-[NSMutableURLRequest setURL:]`
- 请求头：`setValue:forHTTPHeaderField:` / `addValue:forHTTPHeaderField:` / `setAllHTTPHeaderFields:` 的 `User-Agent` 版本字段
- `NSURLSession` 类簇：`dataTaskWithURL:` / `downloadTaskWithURL:` 及其 `completionHandler` 变体
- 弹窗：`UIAlertController` 经 `presentViewController:animated:completion:` 拦截；自定义 `UIView` 弹窗经文本写入钩子 + 视图层级上溯定位容器后隐藏

## 已知限制

- 若接口对 query 做了服务端可校验的签名（如 `X-Gorgon` / `X-Khronos` 一类），改写 URL 后签名必然失配。这种情况要在签名函数之前介入，改 URL 层无效。
- `CFBundleGetInfoDictionary()` 是 CoreFoundation 的 C 函数，不走 Objective-C 方法派发，`NSBundle` swizzle 拦不到；少数框架用它读版本，会出现两处版本号不一致。
- 产物为未签名 dylib，由 TrollFools / TrollStore 注入时随宿主 App 一起重签，无需预跑 `ldid`。
