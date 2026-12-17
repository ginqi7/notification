# 设计文档

> 本文只记录**当前采用的正确方案**。调研过程、被否掉的方案与踩过的坑见 [`Research.md`](./Research.md)。

## 1. 目标

统一采集 macOS 上的两类通知，写入本项目自己的 SQLite 数据库，供检索/展示使用。

```
本机通知      ──┐
（usernoted 库）├─→ 统一入库 → 本项目 SQLite
iPhone 镜像通知 ┘
（Remote 存储）
```

不在范围内：通知的展示 UI、跨设备同步、通知的历史回溯（系统侧保留期很短）。

## 2. 架构决策（结论摘要）

| 决策点   | 采用方案                                                      | 理由                                                                          |
| -------- | ------------------------------------------------------------- | ----------------------------------------------------------------------------- |
| 实时触发 | `AXObserver` 监听 `NotificationCenter` 的横幅事件             | 唯一能做到 50–100 ms 的通道；文件监听无效                                     |
| 内容来源 | **存储为准**（本机 usernoted 库 / 镜像 Remote 存储）          | AX 在勿扰、横幅关闭、分组折叠、隐藏预览时会漏；且缺 bundle id、精确时间、附件 |
| 两者衔接 | **AX 事件拿 identifier → 用 identifier 回存储点名取详情**     | 两个来源的 identifier 完全一致，可 1:1 精确关联，无需模糊匹配                 |
| 补偿     | 低频对账轮询（本机按 `rec_id` 增量；镜像按 section 文件变化） | 捞 AX 漏掉的通知                                                              |
| 入库语义 | 先写 `provisional`（AX 内容），补全后标 `verified`            | 保证不漏，也不阻塞在存储延迟上                                                |

## 3. 数据源

### 3.1 本机通知：usernoted 数据库

```
~/Library/Group Containers/group.com.apple.usernoted/db2/db     (SQLite, 只读打开)
```

相关表：

| 表                                                                                                     | 用途                                     |
| ------------------------------------------------------------------------------------------------------ | ---------------------------------------- |
| `app(app_id, identifier, badge)`                                                                       | app_id ↔ bundle id                       |
| `record(rec_id, app_id, uuid, data, request_date, delivered_date, style, presented, snooze_fire_date)` | 已送达通知，**正文在 `data` 里**         |
| `delivered` / `requests` / `displayed` / `snoozed`                                                     | 投递状态、待投递请求、展示记录、稍后提醒 |

`record.data` 是 **binary plist**，字段：

| 键                                   | 含义                                                            |
| ------------------------------------ | --------------------------------------------------------------- |
| `uuid`                               | 16 字节通知 ID（= AX 横幅的 `AXIdentifier`）                    |
| `app`                                | bundle id                                                       |
| `date`                               | 时间，**Apple 纪元**（2001-01-01），转 Unix：`date + 978307200` |
| `styl`                               | 展示样式                                                        |
| `intl`                               | 是否 interruptive                                               |
| `req.titl` / `req.subt` / `req.body` | 标题 / 副标题 / 正文（多行不截断）                              |
| `req.dest`                           | 目标位置位掩码                                                  |
| `req.ddac`                           | 默认动作相关标记                                                |
| `req.scat`                           | 通知类别（`id` / `opt` / `acts`）                               |
| `resp`                               | 用户响应（动作、前台与否）                                      |

读取方式：`sqlite3 -readonly` 打开（库带 `-wal`，WAL 写入延迟约 1–2 s，与 AX 事件不同步属正常）。

### 3.2 iPhone 镜像通知：Remote 存储

```
~/Library/Group Containers/group.com.apple.UserNotifications/Library/UserNotifications/Remote/default/
├── RemoteDeviceInfo.plist                       配对设备 UUID（= iPhone 镜像配对设备）
├── Library.plist                                索引：iOS bundle id → SectionUUID
├── SectionSettings/<bundleid>.sectionsettings  该 App 在 iPhone 上的通知权限/样式
└── <SectionUUID>/
    ├── Categories.plist                         该 App 注册的通知类别与动作
    ├── DeliveredNotifications.plist             已送达未清除的通知（含正文）
    ├── AttachmentsList.plist                    附件索引
    └── Attachments/<sha1>                       附件实体
```

- `Library.plist` 是**必读的索引**：不读它无法把 `SectionUUID` 目录对应到 app。
- `DeliveredNotifications.plist` 是 `NSKeyedArchiver` 归档（iOS SpringBoard push store 原样转发）。

字段：

| 键                                                | 含义                                  |
| ------------------------------------------------- | ------------------------------------- |
| `AppNotificationIdentifier`                       | 通知 ID（= AX 横幅的 `AXIdentifier`） |
| `AppNotificationTitle` / `AppNotificationMessage` | 标题 / 正文                           |
| `AppNotificationCreationDate.NS.time`             | 创建时间，**Apple 纪元**              |
| `UNNotificationTriggerType`                       | `Push` / `None` 等                    |
| `NotificationType`                                | 内容类型                              |
| `InterruptionLevel`                               | 中断级别                              |
| `PresentationOptions`                             | 展示选项位掩码                        |
| `SBSPushStoreNotificationCategoryKey`             | 通知类别                              |
| `ToneFileName`                                    | 提示音                                |
| `ShouldIgnoreDoNotDisturb` / `EventBehavior.*`    | DND 解析结果                          |

限制：**不是历史库**。用户清掉通知后该文件被改写为 135 字节的空归档（`$null`）。

### 3.3 字段对照

| 统一字段                      | 本机来源                             | 镜像来源                                              | AX 兜底                  |
| ----------------------------- | ------------------------------------ | ----------------------------------------------------- | ------------------------ |
| `identifier`                  | `record.uuid`                        | `AppNotificationIdentifier`                           | 横幅 `AXIdentifier`      |
| `bundle_id`                   | `app.identifier`                     | `Library.plist` 反查                                  | ❌ 只有显示名            |
| `title` / `subtitle` / `body` | `req.titl` / `req.subt` / `req.body` | `AppNotificationTitle` / — / `AppNotificationMessage` | `#title` / — / `#body`   |
| `created_at`                  | `date` + 978307200                   | `AppNotificationCreationDate` + 978307200             | 收到事件的时刻（近似）   |
| `category`                    | `req.scat.id`                        | `SBSPushStoreNotificationCategoryKey`                 | ❌                       |
| `interruption_level`          | `intl`                               | `InterruptionLevel`                                   | ❌                       |
| `sound`                       | `styl` 等                            | `ToneFileName`                                        | ❌                       |
| `attachments`                 | ❌                                   | `AttachmentsList.plist` + `Attachments/`（**只存路径**） | ❌                       |
| `source`                      | `local`                              | `remote`                                              | 由 `来自iPhone` 标记推断 |

**`subtitle` 暂不采集**：镜像存储的样本里没有独立副标题字段，AX 子元素也只有 `#title` / `#body`。
字段先在库里保留（统一模型用），值恒为空，等确认来源后再填。

## 4. 采集流程

### 4.1 实时触发：AXObserver

- 目标进程：`com.apple.notificationcenterui`
  （`/System/Library/CoreServices/NotificationCenter.app`，进程名显示为「通知中心」，**不要**用 `pgrep -l notificationcenter` 找，会因名字本地化而找不到）。
- 观察者挂在 **Application 元素 + 该进程的每个 AXWindow** 上；新窗口出现后需要逐个补挂。
- 关注事件：

| 事件                   | 来源元素                                          | 用途                       |
| ---------------------- | ------------------------------------------------- | -------------------------- |
| `AXWindowCreated`      | Application                                       | 横幅窗口即将出现（最先到） |
| `AXLayoutChanged`      | `AXGroup`（subrole `AXNotificationCenterBanner`） | **取内容的主信号**         |
| `AXUIElementDestroyed` | 横幅元素                                          | 横幅消失，可结束该条的观察 |

横幅元素结构：

```
AXGroup  subrole=AXNotificationCenterBanner
         AXIdentifier = <通知 ID>        ← 与存储的 identifier 完全一致
         AXDescription = "<App 显示名><分隔符><title>, <subtitle?>, <body>[，来自iPhone]"
  ├─ AXStaticText #title    value=<标题>
  └─ AXStaticText #body     value=<正文>
```

**解析规则（重要）**：只读子元素 `#title` / `#body` 的 `AXValue`。
不要切 `AXDescription`——App 名后的分隔符本机是空格、镜像是全角「，」，
多行正文里还有换行，且镜像会在尾部追加 `，来自iPhone`。

### 4.2 内容补全

收到 `AXLayoutChanged` 后：

1. 立刻插入一条 `provisional` 记录（`identifier` + AX 的 title/body + 接收时刻）。
2. **判断来源**：
   - 本地库能按 `identifier` 查到 → 本地通知；
   - 否则尝试镜像存储 → 镜像通知。
3. **本地补全**：`select ... from record where uuid = <identifier>`，解 `data` → 补 bundle_id / created_at / category / interruption_level。
4. **镜像补全**：遍历 `Library.plist` 的 section（或用缓存映射），在该 section 的 `DeliveredNotifications.plist` 中按 `AppNotificationIdentifier` 查找 → 补 bundle_id / created_at / 附件路径 / category。
5. 补全成功 → 标 `verified`；失败 → 保留 `origin=ax_only`，交给对账轮询重试。

延迟参考：AX 事件 50–100 ms；镜像存储 +1–2 s；**本机存储因 WAL 落盘抖动可达 2–5 s**（横幅反而要 +5 s）。
因此补全动作带「1.5 s × 6 次」的轻量重试（约 9 s 窗口，可配置）；更慢的情况由下一轮对账兜底。

### 4.3 对账轮询

用于捞 AX 漏掉的通知（勿扰、横幅被关、分组折叠、隐藏预览、进程重启期间的窗口）。

- **触发**：`ChangeWatcher`（FSEvents）递归监听镜像 `Remote/default` 与本机 `usernoted/db2` 目录，文件落盘后约 0.5–1 s 内唤醒对账（去抖 0.35 s）；
  同时保留 **60 s** 兜底轮询，通过配置项 `reconcile_interval` 可调（不重启也能生效）。
- **本机**：记 `max(rec_id)` 水位，每个周期查增量 → 补入库。
- **镜像**：每个周期检查 `Library.plist` 与各 `<SectionUUID>/DeliveredNotifications.plist` 的 `mtime+size`；
  有变化则整份解析，与已入库的 `identifier` 做**差集**入库（该文件是累积列表，不是单条事件）。
- 对账窗口需覆盖镜像通知的保留期（用户清除后即丢，间隔越小漏得越少）。

## 5. 本项目 SQLite 设计（字段草案）

| 字段                          | 类型        | 说明                                              |
| ----------------------------- | ----------- | ------------------------------------------------- |
| `id`                          | INTEGER PK  | 自增                                              |
| `identifier`                  | TEXT UNIQUE | 通知 ID（两源同一空间，可直接做主键去重）         |
| `source`                      | TEXT        | `local` / `remote`                                |
| `origin`                      | TEXT        | `store` / `ax_only`                               |
| `verified`                    | INTEGER     | 是否已被存储补全                                  |
| `bundle_id`                   | TEXT        | 可空（`ax_only` 时缺）                            |
| `app_name`                    | TEXT        | AX 的显示名，兜底用                               |
| `title` / `body`              | TEXT        | —                                                 |
| `subtitle`                    | TEXT        | 暂不采集，恒为空（保留字段）                      |
| `category`                    | TEXT        | —                                                 |
| `interruption_level`          | INTEGER     | —                                                 |
| `created_at`                  | REAL        | Unix 时间（已加 978307200）                       |
| `received_at`                 | REAL        | 本机收到 AX 事件的时刻                            |
| `attachments`                 | TEXT (JSON) | 镜像来源才有；**只存路径列表**，不下载/不复制实体 |
| `raw`                         | BLOB/TEXT   | 原始记录（plist 解出的 JSON），便于格式变更后回溯 |

## 6. 去重与幂等

- 唯一键就是 `identifier`（本机 = `record.uuid`，镜像 = `AppNotificationIdentifier`，两者与 AX `AXIdentifier` 完全一致）。
- 插入用 `INSERT ... ON CONFLICT(identifier) DO UPDATE`，`provisional` → `verified` 是同一行的更新。
- 镜像的累积列表用差集：`identifier not in (已入库集合)`。
- 注意 identifier 可能是 UUID 字符串，也可能像 Health 那样是 `818938800.000000` 这种非 UUID 形式，统一按字符串处理。

## 7. 降级与容错

| 场景                             | 行为                                  |
| -------------------------------- | ------------------------------------- |
| 存储 directory 读不到 / 格式变更 | 只依赖 AX；`origin=ax_only`，日志告警 |
| AX 权限被撤销                    | 退化为纯轮询（延迟升高但不中断）      |
| 勿扰 / 横幅关闭                  | 只有对账轮询能捞到，属预期            |
| 镜像通知被清空（plist 变空归档） | 该条保留 `ax_only`，无法补齐，属预期  |
| 系统升级导致私有格式变化         | 解析层隔离，失败不影响入库流程        |

## 8. 运行时要求

- **辅助功能（Accessibility）权限**：必需，AX 事件依赖它。实测 AX 事件不需要屏幕录制权限。
- 存储读取：直接读 group container 即可（非沙盒进程）。**不要**把采集器做成沙盒 App。
- 系统版本：本方案在 macOS 27.2.1 (26B131) 实测；`usernoted` 与 Remote 存储均为私有实现，升级需回归。
- 依赖的私有实现清单（升级重点回归）：
  1. `NotificationCenter` 的横幅 AX 结构（subrole / identifier / 子元素 id）
  2. `record.data` 的 plist 键名
  3. `Remote/default` 的目录布局与 `Library.plist` 结构
  4. `DeliveredNotifications.plist` 的归档类与键名

## 9. 已定 / 待定

已定：

- [x] 对账间隔：默认 **60 s**，配置项 `reconcile_interval` 可调。
- [x] 附件：**只存路径**（`<SectionUUID>/Attachments/<sha1>` 的文件路径），不复制/下载实体。
- [x] `subtitle`：**暂不采集**，字段保留但恒为空，不做进一步验证。

待定：

- [ ] 分组折叠（「XX 和另外 N 条」）时 AX 的表现，以及对账轮询能否完整恢复。
- [ ] 同一 App 的镜像与本地通知是否会出现 identifier 冲突（理论不会，但需在长期运行中校验）。
- [ ] 附件路径的有效期：文件被清空后路径失效，是保留还是标记为 `expired`。
