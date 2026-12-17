# notif

采集 macOS **本机通知**与 **iPhone 镜像通知**，合并写入一个 SQLite 库。
设计见 [`Design.md`](./Design.md)，调研与踩坑见 [`Research.md`](./Research.md)。

## 快速开始

```bash
swift build -c release

./.build/release/notif init      # 写默认配置 + 建库
./.build/release/notif status    # 看两个来源是否可用
./.build/release/notif once      # 导一次历史（本机 + 镜像当前未清除的）
./.build/release/notif list -n 20             # 最近 20 条，JSON 数组
./.build/release/notif list --app bark       # 某个 App 的通知
./.build/release/notif get <ID>        # 某条通知的详情
./.build/release/notif watch     # 常驻：AX 实时监听 + 文件变化触发对账 + 60s 兜底轮询
```

首次运行需要**辅助功能**权限：
系统设置 → 隐私与安全性 → 辅助功能 → 添加运行它的可执行文件（或终端）。

## 命令

| 命令 | 说明 |
| --- | --- |
| `watch` | 常驻。AX 实时监听 + 文件变化触发对账（镜像/本机存储落盘即同步）+ 60s 兜底轮询（默认命令） |
| `once` | 跑一次对账就退出，适合验证解析是否正常 |
| `list [-n N] [--app <关键词>]` | 以 **JSON 数组**输出最近 N 条（默认 20）；`--app` 按 App（bundle id 或显示名，子串匹配，大小写不敏感）过滤 |
| `apps [N]` | 列出库里有哪些 App 及各多少条（JSON 数组，默认 100） |
| `get <ID>` | 按通知 ID 取一条，输出 **JSON 对象**；找不到输出 `null` 且退出码 1 |
| `status` | 配置、库、来源可用性、记录数、权限状态 |
| `init` | 写默认配置并建库 |

### 调试命令

| 命令 | 说明 |
| --- | --- |
| `debug ax [秒]` | 只打印 AX 横幅事件，用于排查 AX 监听/权限/触发器 |
| `lookup <id>` | 在两个存储里查某个通知 ID（调试补全逻辑） |

## 配置

`~/.config/notif/config.json`（每轮对账都会重读，改完不用重启）：

```json
{
  "reconcile_interval": 60,
  "db_path": "~/.config/notif/notif.sqlite3",
  "attachments": "paths_only",
  "log_level": "info",
  "completion_retries": 6,
  "completion_retry_delay": 1.5
}
```

| 键 | 说明 |
| --- | --- |
| `reconcile_interval` | 对账间隔秒数，默认 60 |
| `db_path` | 本项目数据库路径 |
| `attachments` | 附件策略，当前只有 `paths_only`（只存路径） |
| `log_level` | `debug` / `info` / `warn` / `error` |
| `completion_retries` / `completion_retry_delay` | AX 事件后补全内容的重试次数与间隔（本机 WAL 有 2–5s 抖动） |

## App 显示名怎么来的

`app_name` 不是从通知本身读出来的，按这个优先级解析：

1. **AX 横幅上的名字**（系统已本地化，用户真正看到的那个）→ 同时写进 `app_names` 表缓存
2. `app_names` 表里学到的（同一 bundle 的历史值）
3. 从 `bundle_id` 反查：`InfoPlist.strings`（按系统语言，微信→「微信」）→
   `CFBundleDisplayName`/`CFBundleName` → `.app` 文件名
4. `com.apple.ncprefs.plist` 里记录的 `path`（**App 已卸载**也能从路径名推出名字）

学到 AX 的名字后，会把该 bundle 下已有的旧名字一并统一（第一次跑会对历史行回填）。
仍然可能为 null 的情况：iOS 侧 App（本机没有 bundle）、系统中心类条目（`_system_center_:…`）、
以及从未弹过横幅又已卸载的 App。

## 数据库

`notifications` 表：一条通知一行，`identifier` 唯一。

- `source`：`local` / `remote`
- `origin`：`store`（内容来自系统存储）/ `ax_only`（只拿到 AX 横幅内容）
- `verified`：是否已用存储补全（`ax_only` 的行会在后续对账中升级为 `store`）
- `raw`：原始记录（plist 解出的 JSON），系统格式变化时可回溯

命令行看数据（JSON，可直接 `| jq`）：

```bash
# 最近 5 条
./.build/release/notif list -n 5 | jq '.[] | {created_at, bundle_id, title}'

# 库里有哪些 App、各多少条
./.build/release/notif apps

# 某个 App 的通知（bundle id 片段、显示名、中文都能过滤）
./.build/release/notif list --app bark
./.build/release/notif list --app 脚本 -n 5
./.build/release/notif list --app com.apple.scripteditor2

# 某条详情（ID 支持大小写/有无连字符）
./.build/release/notif get 85A590DA-DBC2-4D6F-B580-E1775D9D5B55
./.build/release/notif get 818938800.000000     # 非 UUID 形态的 ID 也能取
```

常用 SQL 查询：

```sql
-- 最近 20 条
select datetime(created_at,'unixepoch','localtime') t, bundle_id, title, body
from notifications order by created_at desc limit 20;

-- 还没补全的
select identifier, source, app_name, title from notifications where verified = 0;

-- 镜像来源（iPhone）
select datetime(created_at,'unixepoch','localtime'), bundle_id, title, body
from notifications where source = 'remote' order by created_at desc;
```

## 常驻运行（launchd）

```bash
cp deploy/com.local.notif.plist ~/Library/LaunchAgents/
# 按实际路径改 ProgramArguments
launchctl load ~/Library/LaunchAgents/com.local.notif.plist
tail -f ~/Library/Logs/notif.log
```

注意：launchd 拉起的是**独立进程**，需要单独授予辅助功能权限
（第一次启动会弹系统提示，或手动把该二进制加到辅助功能列表）。

## 代码结构

| 文件 | 职责 |
| --- | --- |
| `main.swift` | 命令行入口与各子命令 |
| `Config.swift` | 配置读取、默认值 |
| `AXWatcher.swift` | `AXObserver` 监听 NotificationCenter 横幅 |
| `Collector.swift` | AX 事件 → 落库（provisional）→ 用 identifier 回存储补全 |
| `Reconciler.swift` | 对账（本机按 rec_id 水位、镜像按文件指纹），支持事件唤醒 + 定时兜底 |
| `ChangeWatcher.swift` | FSEvents 监听镜像/本机存储目录，变化时立即唤醒对账 |
| `LocalStore.swift` | 读 `usernoted` 的 SQLite（只读）+ 解 `record.data` |
| `RemoteStore.swift` | 读 iPhone 镜像的 `Remote/default` 存储 |
| `BPlist.swift` | 极简 binary plist 解析器（拿到 UID） |
| `KeyedArchive.swift` | `NSKeyedArchiver` 归档解引用 |
| `Database.swift` | 本项目 SQLite（建表、幂等 upsert、水位） |
| `Models.swift` | 统一记录模型、ID 规范化、时间纪元换算 |

## 已知限制

- 依赖私有实现（AX 横幅结构、`usernoted` 的 plist 键、Remote 存储布局），系统升级可能需要回归。
- 镜像通知**不是历史库**：用户在通知中心清空后就没了，靠对账间隔兜底，间隔越小漏得越少。
- AX 在勿扰 / 横幅关闭 / 分组折叠 / 隐藏预览时收不到，这类靠对账补齐。
- `app_name` 对 **iOS 侧 App** 只能靠 AX 学到：镜像通知在第一次弹横幅后才有名字，
  老的历史行可能是 null（不会去编）。
- `attachments` 目前是 **section 级**路径（系统没有「这条通知有哪些附件」的直接归属关系）。
- `subtitle` 暂不采集：镜像源没有独立字段，字段保留但恒为空。
