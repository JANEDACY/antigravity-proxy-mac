# Antigravity Proxy for macOS

专为 macOS（Apple Silicon）打造的 **Google Antigravity 免 TUN 透明代理注入工具与原生菜单栏应用**，内置 **实时 Token 与 Prompt Cache 缓存命中统计面板**。

主要解决两个痛点：
1. **校内 VPN（如 EasyConnect）与个人代理软件（如 Clash / iKuuuVPN / v2ray / Surge）打架**：让代理软件**无需开启 TUN / 全局虚拟网卡模式**，仅将 Antigravity 及其底层子进程的出站外网流量定向转发到本地 SOCKS5 / HTTP 代理端口，内网与校内网段自动直连，互不干扰。
2. **实时查看输入、命中缓存与输出 Token**：直接解析本地 Antigravity 会话日志（`~/.gemini/antigravity/brain/*/transcript.jsonl`），在菜单栏与面板中实时展示当前会话 / 今日 / 近 7 天 / 全部历史的 `input_tokens`、`cache_read_tokens`、缓存命中率与 `output_tokens`。

---

## 核心特性

- **DYLD_INTERPOSE 透明注入（无需内核扩展/TUN）**：`libantigravity_proxy.dylib` 拦截 `getaddrinfo` / `freeaddrinfo` / `connect`，原生支持 SOCKS5（含 RFC 1929 账密认证）与 HTTP CONNECT（含 Basic 认证）。
- **跨进程共享 FakeIP（`198.18.0.0/15`）**：通过共享内存 `fakeip.shm` 在 Electron 主进程与 Go `language_server` 子进程间同步域名映射，避免底层直连 DNS 绕过代理。
- **不修改原版 `/Applications/Antigravity.app`**：使用 APFS Copy-on-Write (`cp -cR`) 克隆到 `~/Library/Application Support/AntigravityProxy/Runtime/Antigravity.app` 后由内向外完成 ad-hoc 重签，几乎不额外占用硬盘空间。
- **Patch Guard 版本守护**：每次启动自动校验原版版本号、`language_server` 修改时间与动态库哈希，原版升级后自动增量同步副本并重签。
- **本地代理端口自动探测**：开箱支持 iKuuuVPN（`12002`）、Clash / Clash Verge / Mihomo（`7890`、`7897`、`7891`、`7892`、`7893`）、v2ray/Xray（`10808`、`10809`）、sing-box（`2080`）、Surge（`6152`、`6153`），也支持任意自定义端口与热更新。
- **出口 IP 与连通性一键检测**：通过当前代理检测出口 IP（Cloudflare Trace / ipify / ipinfo 回退）、`oauth2.googleapis.com` 与 `generativelanguage.googleapis.com`。
- **实时 Token 与缓存统计**：展示总输入、新增未缓存（`input_tokens`）、命中缓存（`cache_read_tokens`）、缓存命中率（%）、输出（`output_tokens`），支持按模型汇总及单会话每一步（Step）调用明细。

---

## 环境要求

- macOS 14.0+（Apple Silicon arm64）
- Xcode Command Line Tools（提供 `clang`、`swiftc`、`codesign`）
- 已安装官方原版 `/Applications/Antigravity.app`

---

## 快速构建与安装

```bash
git clone https://github.com/JANEDACY/antigravity-proxy-mac.git
cd antigravity-proxy-mac

# 编译动态库与 SwiftUI 菜单栏应用
make build

# 运行本地 Mock SOCKS5/HTTP 端到端测试（包含 FakeIP、账密认证、回环直连绕过）
make test

# 安装到 /Applications/AntigravityProxy.app
make install
```

---

## 日常使用 3 步走（不用懂网络原理）

### 第 1 步：准备你的网络软件
- **校内 VPN**：正常连接即可，不用做任何特殊设置（内网 IP 段如 `10.x.x.x`、`172.16.x.x`、`192.168.x.x` 会自动直连）。
- **自己的代理软件（如 iKuuuVPN / Clash Verge / Mihomo）**：
  1. 正常打开软件并选好节点；
  2. **确认关闭里面的「TUN 模式 / 虚拟网卡模式」**，避免与校内 VPN 抢网卡。

### 第 2 步：打开 `AntigravityProxy.app` 并检测连通性
1. 在「应用程序」中打开 `AntigravityProxy.app`（顶部菜单栏会出现网络盾牌图标 `AGP`，同时弹出控制面板）。
2. 软件会自动探测本机正在监听的代理端口；也可在「代理设置」中手动填写端口。
3. 点击 **「检测出口 IP 与连通性」**：确认出口 IP、Google OAuth 与 Gemini API 均显示绿色。

### 第 3 步：启动「代理版 Antigravity」
1. 如果之前已经打开了原版 Antigravity，请先按 `Cmd + Q` **完全退出原版**。
2. 点击 **「启动代理版 Antigravity」**（首次启动会自动通过 APFS CoW 克隆并重签 Runtime 副本）。

---

## 目录结构

```text
antigravity-proxy-mac/
├── dylib/
│   ├── antigravity_proxy.c          # DYLD_INTERPOSE 透明代理与 FakeIP 共享表
│   └── test_dylib.c                 # 端到端验证测试客户端
├── app/
│   ├── Models.swift                 # 配置、日志、Runtime 与状态模型
│   ├── ProxyManager.swift           # 配置管理、端口扫描、连通性检测、日志 tail
│   ├── RuntimeManager.swift         # APFS CoW 克隆、inside-out 重签、Patch Guard
│   ├── TokenUsageManager.swift      # transcript.jsonl 解析与缓存命中率统计
│   ├── Views.swift                  # SwiftUI 控制面板（概览/Token/设置/日志/Patch Guard）
│   └── main.swift                   # NSStatusItem 菜单栏应用与 CLI 工具模式
├── resources/
│   ├── Info.plist
│   └── runtime-entitlements.plist
├── scripts/
│   ├── build.sh                     # 构建并签名 AntigravityProxy.app
│   └── test_e2e.py                  # 本地 SOCKS5 / HTTP CONNECT 自动化测试框架
├── Makefile
├── LICENSE
└── README.md
```

---

## 常见问题

- **为什么提示“原版正在运行中”不能启动代理版？**
  - 原版和代理版共用同一份本地用户数据目录，macOS 上同时开启会触发 Electron 单实例锁冲突。请先按 `Cmd + Q` 退出原版，再启动代理版。
- **想切回直接用原版怎么办？**
  - 完全退出代理版后，直接从「应用程序」打开原版 Antigravity 即可；原版 `/Applications/Antigravity.app` 自始至终不会被修改。
- **支持命令行无头同步或检测吗？**
  - 支持：
    - `AntigravityProxy --sync-only`：仅同步并重签 Runtime 副本
    - `AntigravityProxy --check-connectivity`：检测当前配置代理的出口 IP 与连通性
    - `AntigravityProxy --token-stats`：打印所有本地会话的 Token 与缓存汇总

---

## 致谢与协议

- 核心思路参考了 Windows 端开源项目 [yuaotian/antigravity-proxy](https://github.com/yuaotian/antigravity-proxy)。
- 本项目基于 [MIT License](LICENSE) 开源。
