# My desk

自己做的 Mac 桌面，功能是根据个人喜好一点点添加的。若有需要的功能，可在上方 Issues 里留言。

一个 macOS 桌面卡片小工具：无底板白字、直接贴在壁纸上，不占 Dock、不进程序坞图标栏（菜单栏常驻）。

## 功能

- **中间大时钟**：可调大小、锁定、拖动；下方显示日期、所在地天气、启动盘可用容量（只显示数字+G，如 `804G`）
- **未来 7 天事件**：读系统日历（EventKit）
- **提醒事项**：读系统提醒，可新增、点圆圈完成，同步回系统
- **月历**：翻月箭头、事件圆点、点日期列当天事件
- **Apple Music 播放卡**：封面、歌名、歌手、上一首/暂停/下一首、进度条可拖动跳转、两行同步歌词
- **自选股票卡**：一只 A 股实时现价与涨跌幅，红涨绿跌；交易时段（工作日 9:30–11:30、13:00–15:00）每 10 秒刷新，非交易时段显示收盘价
- **外接硬盘图标靠左**：新挂载的外接卷图标自动排到屏幕左列；桌面散文件不动
- 每张卡可拖动摆放、右键或菜单锁定/解锁、显示/隐藏；菜单可一键恢复默认布局
- 位置、锁定、显示状态持久化到配置文件

## 系统要求

- macOS 14 或更新
- 从源码构建需要 Xcode 命令行工具（`xcode-select --install`），用到 `swiftc`

## 安装（从源码构建）

```bash
git clone https://github.com/Ninjaxia/mydesk.git
cd mydesk
./build.sh
```

脚本会编译并安装到 `~/Applications/My desk.app` 然后启动。

首次启动系统会依次申请权限，按需点允许：

| 权限 | 用途 | 不给会怎样 |
| --- | --- | --- |
| 日历（完全访问） | 未来 7 天事件、月历事件 | 事件卡和月历为空 |
| 提醒事项（完全访问） | 提醒卡显示/新增/完成 | 提醒卡为空 |
| 定位 | 时钟下所在地天气 | 改用 IP 定位，再失败用配置文件里的默认城市 |
| 自动化（Finder / Music） | 外接硬盘图标靠左、读 Apple Music 正在播放 | 对应功能不工作 |

> 说明：默认是 ad-hoc 签名。自己编译自己用没问题；把编译好的 App 发给别人时，对方 Mac 的 Gatekeeper 可能拦截，需右键点 App 选「打开」。正式分发请用自己的 Apple Developer ID 签名并公证（见下）。

## 配置

配置文件在 `~/Library/Application Support/MyDesk/config.json`，首次启动自动生成。改完重启 App 生效。示例见 [`config.example.json`](config.example.json)。

主要可改项：

- `stockSymbol`：自选股票代码，带市场前缀，如 `sz000001`（深市）、`sh600000`（沪市）、`bj430047`（北交所）。默认示例 `sz000001`。
- `fallbackCity` / `fallbackLatitude` / `fallbackLongitude`：定位和 IP 定位都失败时的天气城市，默认北京。
- `clockScale` / `clockShadow`：时钟大小与阴影。
- `cards`：每张卡的位置、锁定、显示状态（一般不用手改，拖动和菜单操作会自动写回）。

## 图标与壁纸

本仓库**不包含**原作者自用的壁纸和图标素材（涉及第三方版权）。没有图标也能正常运行：菜单栏会用系统符号图标，App 用默认图标。

想用自己的图，把文件放进 `assets/` 再重新运行 `./build.sh`，详见 [`assets/README.md`](assets/README.md)：

- `assets/AppIcon.png`（建议 1024×1024）
- `assets/menubar.png` / `assets/menubar@2x.png`（菜单栏模板图，黑线透明底）

壁纸请在系统设置里自行更换，本 App 不会改你的壁纸和桌面文件。

## 数据来源说明

- 天气：Open-Meteo 公开接口；IP 定位兜底：ipapi.co。定位坐标只用于查天气。
- 歌词：按歌名+歌手匹配 LRCLIB 同步歌词；封面取不到时用 iTunes Search 兜底。串流歌曲的歌词系统本身取不到，所以走联网匹配。
- 股票行情：腾讯财经公开接口为主源、新浪财经为备源。两者都是财经网页的非官方公开接口，无正式文档，可能限流或改字段；拉取失败时卡片保留上次数据并标注，不会空白。行情仅供参考，不构成投资建议。
- 日历、提醒、音乐数据都只在本机读取，不上传。

## 正式分发（签名与公证）

```bash
BUNDLE_ID=com.yourname.mydesk \
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
./build.sh
# 然后用 notarytool 公证并 stapler 装订，细节见 Apple 官方文档
```

请把 `BUNDLE_ID` 换成你自己的反域名标识，不要用默认的 `com.example.mydesk` 正式发布。

## 已知限制

- 目前是单文件 Swift 程序（`main.swift`），没有 Xcode 工程；改功能直接改这个文件。
- 股票卡目前只显示一只股票。
- 歌词匹配依赖 LRCLIB 收录，冷门歌可能没有同步歌词。
- 外接硬盘靠左通过 AppleScript 操作 Finder，个别 macOS 版本可能需要重新授权自动化权限。

## 许可证

本项目采用 MIT 许可证，见 [`LICENSE`](LICENSE)。
