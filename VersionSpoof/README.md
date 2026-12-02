# VersionSpoof

按接口路径精准伪装版本号的注入用 dylib（iOS 14+，非越狱，TrollFools / TrollStore 注入）。

纯 Objective-C Runtime（`objc/runtime.h` + `__attribute__((constructor))`），不使用 `%hook` / `%orig`，不引入 CydiaSubstrate / ElleKit / Logos，仅链接 `Foundation` 与 `UIKit`，单文件源码可直接 `clang` 编译。

## 行为

| 项 | 规则 |
| --- | --- |
| 全局版本号 | **恒为原生 28.4.0**，不 hook `NSBundle` / `infoDictionary` / `objectForInfoDictionaryKey:`；`/webcast/` 直播与视频流、主页等非白名单接口读到与发出的一律是 28.4.0 |
| 伪装范围 | 仅 URL 路径**整段**命中 `passport`、`app_alert_check`、`check_version` 的请求 |
| query 改写 | `version_code=` / `app_version=` / `manifest_version_code=` → `41.3.0`；`update_version_code=` → `41309900` |
| User-Agent | 仅白名单请求：`28.4.0` → `41.3.0`，`280400` → `413001`（带数字边界，`128.4.0`、`2804001` 不会误改） |
| 更新弹窗（可选编译） | 默认 `POPUP_BLOCK=0`，产物里**不含任何 `UIViewController` 方法替换**；`POPUP_BLOCK=1 ./build.sh` 才编入拦截逻辑（`UIAlertController` 弱词判定 + 自定义弹窗强短语 + 登录流程类名放行 + 判定异常一律放行） |

`/passport_info/`、`/mypassport/` 这类近似段不命中；非白名单请求传入的 `NSURL` 原对象直接放行，不做任何改写。

## 编译

```bash
cd VersionSpoof
./build.sh
# 产物: build/libmedia_ext.dylib （arm64 + arm64e fat，默认不含 UI hook）

POPUP_BLOCK=1 ./build.sh
# 需要同时拦截更新弹窗时，编入 present 拦截逻辑
```

手动编译：

```bash
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
clang -arch arm64 -dynamiclib -fobjc-arc -O2 \
      -isysroot "$SDK" -mios-version-min=14.0 \
      -framework Foundation -framework UIKit \
      -Wl,-undefined,dynamic_lookup \
      -install_name @executable_path/libmedia_ext.dylib \
      -o libmedia_ext.dylib VersionSpoof.m
```

## Hook 点

| 类 / 方法 | 作用 |
| --- | --- |
| `-[NSMutableURLRequest setURL:]` | 白名单命中的 URL 改 query；落地后补写此前写入的 UA |
| `-[NSMutableURLRequest setValue:forHTTPHeaderField:]` | `User-Agent` 且当前 URL 命中白名单时才改写 |
| `-[NSMutableURLRequest addValue:forHTTPHeaderField:]` | 同上，覆盖用 `addValue:` 写 UA 的网络库 |
| `-[NSURLRequest initWithURL:]`、`-initWithURL:cachePolicy:timeoutInterval:` | 覆盖 `requestWithURL:` 与 `alloc/init` 创建路径（不经过 `setURL:`） |
| `-[UIViewController presentViewController:animated:completion:]` | 更新 / 升级 / 版本过低弹窗拦截 |

所有 hook 通过 `class_copyMethodList` + `method_setImplementation` 安装在 `NSURLRequest` / `NSMutableURLRequest` 的**真实类族**上（含 `__NSCFURLRequest` 这类私有实现类），原 IMP 按类登记后回调用。

## 验收

1. 启动宿主 App，日志里应出现：`[VersionSpoof] loaded: ... 共登记 N 处 hook`，N > 0 才说明 hook 装上了。
2. 抓包过滤 `/passport/|/app_alert_check/|/check_version/`：应为 `version_code=41.3.0`、`update_version_code=41309900`，UA 含 `41.3.0` 与 `413001`。
3. 同名过滤下抓 `/webcast/`、`/aweme/v1/feed/`、首页接口：`version_code`、`app_version`、UA 必须仍是 `28.4.0` / `280400`。
4. 更新提示弹窗不再出现；登录流程正常。

## 已知限制

- 若接口对 query 做了服务端可校验的签名（`X-Gorgon` / `X-Khronos` 一类），改写 URL 后签名必然失配，需要在签名函数之前介入，改 URL 层无效。
- `CFBundleGetInfoDictionary()` 是 CoreFoundation 的 C 函数，不走 Objective-C 派发；本实现不碰 `NSBundle`，因此 App 内读取到的 `CFBundleShortVersionString` 始终是原生的 28.4.0（这正是设计目标）。
- 产物为未签名 dylib，由 TrollFools / TrollStore 注入时随宿主 App 一起重签，无需预跑 `ldid`。
