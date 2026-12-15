# 调研记录

> 配套文档：[`Design.md`](./Design.md)（当前采用的方案）。
> 本文是**过程记录**：踩过的坑、被否掉的方案、以及支撑结论的实测证据。供后续 AI/人复盘用。

## 0. 环境

```
macOS 27.2.1 (26B131)  arm64
iPhone 镜像：/System/Applications/iPhone Mirroring.app  (com.apple.ScreenContinuity)
已配对设备：39099DA9-2E7E-4560-A4B1-E2459562868D
调研日期：2026-12-14
```

## 1. 问题与结论对照

| 问题 | 结论 | 证据 |
| --- | --- | --- |
| AX 能否实时告诉我们「此刻有通知」？ | **能**，`AXObserver` 是内核侧推送，非轮询 | 自测通知 50–90 ms 内收到 `AXWindowCreated` + `AXLayoutChanged` |
| 横幅在哪个进程？ | `com.apple.notificationcenterui`（NotificationCenter.app） | 在错误进程上找不到任何横幅元素 |
| 本地通知有数据库记录吗？ | 有，`usernoted/db2/db` | 表 `app/record/delivered/requests` |
| 本地库里有正文吗？ | 有，嵌在 `record.data` 的 `req` 子字典 | 递归 dump 后可见 `req.titl/subt/body` |
| iPhone 镜像通知在本地库里吗？ | **不在** | `app` 表 185 个标识，无任何 iOS bundle id |
| 那它在哪？ | `group.com.apple.UserNotifications/.../Remote/default/` | `RemoteDeviceInfo.plist` 的 UUID 与 `onenessPairedDeviceID` 一致 |
| 镜像通知会不会弹 Mac 原生横幅？ | **会**，且尾部带 `，来自iPhone` | 两条 Bark 推送实测 |
| AX 的 ID 能和存储对上吗？ | **能，完全相等** | 本机 `00E65D00-…` = rec 51120；镜像 `9F6EA4E0-…` = plist 同名字段 |
| 文件监听能不能当触发器？ | **不能** | FSEvents / kqueue 对两个存储目录均静默 |
| `log stream` 能不能当触发器？ | 勉强（只会拿到 app + uuid） | 正文被脱敏为哈希 |

## 2. 时间线（实测）

```
19:00 附近  确认 usernoted 库无 iOS bundle id；发现 Remote/default 目录
            → 一度以为"UUID 目录无法映射到 App"（错，漏了 Library.plist）
19:01       用 osascript 自测本地通知：AX 50–90ms、db +2s
19:03–19:05 文件监听实验：FSEvents/kqueue 对 db2、Remote 均无事件
            → 对照实验证明机制本身可用（/tmp、~/Library/Preferences 都能收到）
19:06       log stream 实验：能看到投递记录，但正文是哈希
19:19       修正本地库结论：正文在 record.data 的 req 子字典里（50/50 有正文）
19:26       建立组合探针（AX + 存储轮询 + db 水位 + log stream）
19:28       用户第 1 条 Bark：存储 +2s，横幅 +5s；本地库无记录
19:32       用户第 2 条 Bark：存储 +1s，横幅 +4.7s；identifier 完全对上
```

## 3. 踩坑记录（按严重程度）

### 坑 1：探针挂在错的进程上

- **现象**：`AXObserver` 注册了 15 种通知，`osascript` 发通知后**零事件**；AX 树里 `AXWindows` 为空。
- **原因**：以为横幅由 `UserNotificationCenter.app`（`com.apple.UserNotificationCenter`）承载。
  实际横幅属于 **`NotificationCenter.app`（`com.apple.notificationcenterui`）**。
- **正确做法**：先 `CGWindowListCopyWindowInfo` 找出新出现窗口的 owner（当时显示「通知中心」），再定位 pid。

### 坑 2：进程名被本地化，`pgrep -l` 找不到

- **现象**：`pgrep -lf notificationcenter` 返回空，但窗口明明在。
- **原因**：进程在 ps 里显示为「通知中心」；`/System/Library/CoreServices/NotificationCenter.app` 确实在跑（pid 1110）。
- **正确做法**：按可执行文件路径 `ps aux | grep NotificationCenter.app` 或按 bundle id 取 pid。

### 坑 3：文件监听完全无效（两次误判风险最高的实验）

- **现象**：`FSEventStreamCreate`（`kFSEventStreamCreateFlagFileEvents`）与 kqueue（`O_EVTONLY` + `.write`）
  对 `usernoted/db2`、`Remote/default` 监听，发通知后**一条事件都没有**。
- **对照实验**（证明不是代码问题）：
  - `/tmp/fstest` 里 touch 文件 → 立即收到事件；
  - `~/Library/Preferences` 写 plist → 收到事件；
  - `~/Library/Group Containers/…ScreenContinuityServices/Library/Caches` 建文件 → 收到事件。
- **原因**：SQLite 只改 WAL 文件内容，不产生目录项变动（kqueue 目录监听天然收不到）；
  FSEvents 对这些写入也没有上报（疑似 fseventsd 对这类 vnode 写入不记录）。
- **正确做法**：不要依赖文件事件。实时靠 AX，兜底靠定时轮询 `mtime+size`。
- **教训**：文件监听失败时一定要做**对照实验**，否则会把「机制不可用」误判成「代码写错了」，反之亦然。

### 坑 4：只看前 5 个文件就得出「从不保存正文」的错误结论

- **现象**：`find . -name DeliveredNotifications.plist | head` 命中的 5 个文件全是 135 字节的 `$null` 空归档，
  于是判断「镜像存储不含正文，只能在横幅上抓」。
- **真相**：全量统计后发现有 4227 / 4548 / 7512 / 10786 字节的非空归档，里面标题正文齐全。
- **正确做法**：`find ... -exec stat -f %z {} \; | sort | uniq -c` 先看**大小分布**，再看内容。
- **教训**：`head`/`limit` 在这种「按目录分布」的数据上极易造成错误归纳。

### 坑 5：空归档的语义搞错了

- **现象**：多数 section 的 `DeliveredNotifications.plist` 是 135 B 空归档，看起来像「这个 App 从未产生通知」。
- **真相**：它是「**当前**已送达未清除」的列表；用户清空通知中心后会被改写为空。
- **正确做法**：不能当历史库；必须在到达时采集。

### 坑 6：漏掉了唯一能用的索引文件

- **现象**：61 个 `<UUID>/` 目录，无法知道哪个对应哪个 App，一度认为只能靠「很难拿到的 Categories」猜。
- **原因**：`ls` 只看了目录，`Remote/default/` 顶层还有 **`Library.plist`（bundle id → UUID 映射）** 和 `RemoteDeviceInfo.plist`。
- **正确做法**：`find . -maxdepth 1 -type f` 检查顶层散落文件。

### 坑 7：`strings` 前缀误命中，得出「镜像通知进了本地库」的错误结论

- **现象**：`strings usernoted/db2/db | grep com.tencent.xin` 命中 6 次，看起来像是 iOS 微信的通知在本地库里。
- **真相**：命中的是 **`com.tencent.xinwechat`**（Mac 版微信）的前缀。
- **正确做法**：查 `app` 表的 `identifier` 精确比对，别对二进制做子串 grep。

### 坑 8：本地库「看起来没有正文」

- **现象**：`record.data` 顶层键只有 `styl / intl / app / uuid / resp / srce / req / date / orig`，没有 title/body。
- **真相**：正文在 **`req` 这个嵌套子字典**里（`req.titl` / `req.subt` / `req.body`）。
- **正确做法**：递归 dump 一层，别只看顶层键名。

### 坑 9：切 `AXDescription` 提字段

- **现象**：`AXDescription` 看起来是「App名 + 标题 + 正文」的拼接，很诱人。
- **但**：本机是 `<App名> <title>, <subtitle>, <body>`（空格分隔），镜像却是
  `<App名>，<title>, <body>，来自iPhone`（**全角逗号**，且末尾多一个来源标记）；正文还可能含换行。
- **正确做法**：只读子元素 `AXStaticText #title` / `#body` 的 `AXValue`。
  `，来自iPhone` 只在 `AXDescription` 里，**不在** `#body` 里（实测 `#body = 安静点`）。

### 坑 10：时间纪元

- **现象**：plist 里 `date = 818940028.97`，直接当 Unix 时间会差 31 年。
- **真相**：Apple/Core Foundation 纪元 = 2001-01-01；Unix = 值 + `978307200`。
- **另注意**：文件 `mtime` 与 iOS 侧创建时间有 1–5 s 差；不要用 mtime 当业务时间。

### 坑 11：以为镜像通知需要「连接镜像」

- **现象**：iPhone 在使用中时，iPhone镜像 报「iPhone 使用中，锁定 iPhone 以连接」。
- **真相**：**通知转发不依赖镜像窗口**。iPhone镜像 停在报错页时，Bark 推送照样落地镜像存储、照样弹 Mac 横幅。
- **正确做法**：调试通知不要折腾镜像连接；但需要**取真机样本**时，要保证 iPhone 锁屏/闲置。

### 坑 12：以为 `log stream` 能拿到正文

- **现象**：`usernoted` 日志里有 `Delivering <NotificationRecord app:"…" uuid:"…">`，
  `NotificationCenter` 日志里有 `[com.apple.unc:banner] addOrUpdate(record: …)`。
- **但**：DND 行里的 title/body 是哈希（`title: B9DDE2766A5A0B62`）。
- **正确做法**：只把它当辅助信号（拿 app + uuid），不要当内容源。

### 坑 13：AXObserver 挂载粒度

- **现象**：只挂 Application 元素时，窗口内部元素的变化拿不到。
- **正确做法**：Application + 该进程的每个 `AXWindow` 都挂；新窗口出现后补挂。
  且横幅只存活约 5 s，事件回调里必须**立刻同步取值**。`AXUIElementDestroyed` 时元素已失效（属性为空），别在里面读内容。

### 坑 14：脚本/工具层面的坑（写探针时踩的）

| 现象 | 原因 | 正确做法 |
| --- | --- | --- |
| `declare -A: invalid option` | macOS 自带 `/bin/bash` 是 3.2，无关联数组 | 用「整表快照字符串比对」或换 `/opt/homebrew/bin/bash` |
| `[ … ]: syntax error: operand expected (error token is "…/Group Containers/…")` | `for f in $(find …)` 遇路径含空格被分词 | `find … -print0` + `while IFS= read -r -d ''` |
| `stat -f %Sm` 报 "cannot read file system information" | PATH 里的 `stat` 是 GNU coreutils | 写死 `/usr/bin/stat` |
| 脚本 `while` 循环立刻结束、日志只打印首尾 | 循环体里的语法错误导致整段被跳过 | 把 stderr 重定向到文件，别丢 |
| Swift 探针重定向到文件后没有任何输出 | stdout 块缓冲，`exit()` 时未 flush | 每行 `fflush(stdout)`，或 `setvbuf` |

### 坑 15：Swift 里解不开 NSKeyedArchiver 的 UID（实现阶段踩到）

- **现象**：想读 `DeliveredNotifications.plist` 的字段，`NSKeyedUnarchiver` 直接失败
  （需要 SpringBoard / UserNotifications 的私有类）；改用
  `PropertyListSerialization` 时，UID 变成私有类型 `CFKeyedArchiverUID`，
  Swift 侧拿不到数值（`String(describing:)` 只有 `{value = 248}`）。
- **更坑的一步**：先 `plutil -convert xml1` 转成 `{"CF$UID": N}` 再解析 **也没用** ——
  CoreFoundation 认出这个模式，又把 UID 还原成 `CFKeyedArchiverUID`。
- **正确做法**：自己按 bplist 规范解析（`BPlist.swift`，约 250 行），
  UID 用自定义 `UIDRef` 表示，再按 `$objects` 索引递归解引用。
  也可以走 `plutil -convert xml1` + 自己写 XML 解析（绕开 CF），但没必要多一次子进程。
- **教训**：CoreFoundation 的「智能」反序列化会把你想要的原始结构吃掉，
  遇到 keyed archive 一律自己解析。

## 4. 被否掉的方案（不要再试）

| 方案 | 否掉的原因 |
| --- | --- |
| FSEvents / kqueue 监听通知存储 | 实测无事件（坑 3） |
| `log stream` 提取正文 | 正文脱敏为哈希（坑 12） |
| 从 `AXDescription` 正则拆字段 | 分隔符与尾部标记不一致、含换行（坑 9） |
| 靠 `AXWindows` 轮询（不用 observer） | 可用但延迟取决于轮询间隔，且横幅仅存活 5 s，极易漏 |
| 在 `UserNotificationCenter` 里找横幅 | 进程不对（坑 1） |
| 认为镜像通知在 `usernoted` 库里 | 本地库无 iOS bundle id（坑 7） |
| 用 `strings` 判断「是否入库」 | 前缀误命中（坑 7） |
| 用 `NSKeyedUnarchiver` / `PropertyListSerialization` 读归档 | 私有类缺失、UID 不可读（坑 15） |
| `plutil -convert xml1` 后再用 CF 解析 | CF 会把 `CF$UID` 还原成私有 UID（坑 15） |

## 5. 复现实验用的探针（临时脚本，均在 /tmp）

| 脚本 | 作用 |
| --- | --- |
| `axtree <bundleid> [depth]` | dump 目标进程 AX 树（role/subrole/identifier/title/desc/value） |
| `axprobe <bundleid> <secs>` | 在 app + 每个 window 上挂 15 种 AX 通知并打印事件，同时 0.2 s 轮询窗口签名做兜底 diff |
| `axbanner` | 专盯 NotificationCenter，打印横幅的 `AXIdentifier` 与子元素 `#title`/`#body` |
| `axpress <bundleid> <按钮名>` | 按 AX 描述点按钮（如「重试」） |
| `wins [secs]` | 用 `CGWindowListCopyWindowInfo` 找新出现的窗口及其 owner |
| `fswatch <dir…>` / `kqwatch <dir…>` | FSEvents / kqueue 监听，用于证伪 |
| `watch.sh` | 组合探针：AX + 存储 mtime/size 轮询 + db `max(rec_id)` 水位 + `log stream` |

关键 API 组合（Swift）：

```swift
// 定位进程
NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui")

// 挂观察者（Application + 每个 AXWindow）
AXObserverCreate(pid, cb, &obs)
AXObserverAddNotification(obs, appElement, "AXWindowCreated" as CFString, nil)
AXObserverAddNotification(obs, windowElement, "AXLayoutChanged" as CFString, nil)
CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)

// 读横幅
AXUIElementCopyAttributeValue(banner, kAXIdentifierAttribute as CFString, &id)   // = 通知 ID
AXUIElementCopyAttributeValue(banner, kAXSubroleAttribute as CFString, &sub)      // AXNotificationCenterBanner
// 子元素里取干净值：AXStaticText 的 identifier == "title" / "body"
```

## 6. 原始样本（脱敏：均为本机自测产生）

### 6.1 AX 事件序列（本地通知）

```
[19:02:17.387] AX-EVENT AXCreated        on AXWindow|AXTitle=Notification Center
[19:02:17.388] AX-EVENT AXWindowCreated  on AXWindow|AXTitle=Notification Center
[19:02:17.392] AX-EVENT AXLayoutChanged  on AXGroup|AXDescription=脚本编辑器 AXOBS_TITLE, AXOBS body
[19:02:22.709] AX-EVENT AXUIElementDestroyed
```

### 6.2 AX 事件序列（镜像通知，第 2 条 Bark）

```
[19:32:47.710] AXLayoutChanged role=AXGroup sub=AXNotificationCenterBanner
                id=9F6EA4E0-2389-4D2B-9E43-9EF64374C3E9
                desc=Bark，yyy666, 安静点，来自iPhone
      child role=AXStaticText id=title val=yyy666
      child role=AXStaticText id=body  val=安静点
```

### 6.3 镜像存储里的同一条

```
/tmp/cap/remote/7F226BD7-…_193244.plist        (10 786 B, 3 条累积)
  title=yyy666  body=安静点
  identifier=9F6EA4E0-2389-4D2B-9E43-9EF64374C3E9   ← 与 AX 完全一致
  created=19:32:43   cat=myNotificationCategory   trigger=Push
```

### 6.4 本地库 record 结构

```
styl: 1
intl: True
app: 'com.apple.ScriptEditor2'
uuid: b'\xbe\xb1\x95p\x9a\xf7Jy\x96\xb5\xd1\x16p\x7f\xd1\xec'
req:
  dest: 7
  body: 'join key test'      ← 正文
  ddac: False
  scat: {id: 'LEGACY', opt: 132, acts: {id: 'ACTION'}}
  titl: 'JOINKEY'            ← 标题
date: 818940028.977102       ← Apple 纪元
orig: 4
resp: {act: 0, for: True}
srce: b')\xd0\x9ekCBMI\xba\x06\x08\xc8\xeb\xec\x8a\xc1'
```

## 7. 对后续维护的提示

- 这套方案 100% 依赖**私有实现**：AX 横幅结构、`usernoted` 的 plist 键、Remote 存储的目录布局。
  系统升级后优先回归这四处（已在 `Design.md` 第 8 节列出）。
- 排查顺序建议：先 `axprobe` 确认事件通不通 → 再确认存储文件是否在变（`stat` 轮询）→ 最后才怀疑解析。
- 验证「有没有漏」最可靠的办法是**对账**：AX 收到的 identifier 集合 vs 存储里的 identifier 集合，做差集即为漏掉的。
