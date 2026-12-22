# Branchi — 免费开源的 Git 客户端，支持 Windows、macOS 和 Linux

<p align="center">
  <a href="../../README.md">English</a> ·
  <a href="README.fa.md">فارسی</a> ·
  <a href="README.ar.md">العربية</a> ·
  <b>简体中文</b> ·
  <a href="README.pt-BR.md">Português (Brasil)</a> ·
  <a href="README.es.md">Español</a> ·
  <a href="README.ja.md">日本語</a> ·
  <a href="README.ru.md">Русский</a>
</p>

<p align="center">
  <img src="../branchi-demo.gif" width="820" alt="Branchi Git 客户端功能演示" />
</p>

**Branchi** 是一款免费开源（MIT）的桌面 Git 客户端，支持 Windows、macOS 和 Linux，采用 **Rust** 核心和 **Flutter** 界面。它涵盖日常 Git 操作，并提供多数 Git 图形化工具所缺少的功能：**一次更新文件夹中的所有仓库**、**仓库和每位作者的活动报告**，以及**内置终端**。

如果你正在寻找 Git 图形化工具，或 Fork、Sourcetree、GitHub Desktop、GitKraken、TortoiseGit 的替代品，不妨试试 Branchi。

应用界面支持简体中文、英语、波斯语、阿拉伯语、巴西葡萄牙语、西班牙语、日语和俄语。

## 功能

- 提交历史与分支、提交搜索、逐文件查看差异
- 分支按文件夹分组（`feature/`、`hotfix/` 等），右键即可合并、变基、新建和删除
- 精确勾选要提交的文件，或一步完成提交并推送
- 支持贮藏（stash）和工作树（worktree），可同时处理多个分支
- 获取、拉取和推送；拉取仅限快进（fast-forward），不会覆盖未提交的更改
- 按计划自动拉取当前分支
- 安全地一次更新文件夹中的所有仓库
- 整个仓库及每位作者的活动报告，可自定义日期范围
- 用标签页同时打开多个仓库
- 内置代码编辑器和终端
- 支持 HTTP、HTTPS 和 SOCKS5 代理，可全局或按仓库设置
- 浅色和深色主题
- 日常使用无需单独安装 Git

## 截图

<p>
  <img src="../screenshots/history.png" width="400" alt="提交历史" />
  <img src="../screenshots/changes.png" width="400" alt="更改与提交" />
</p>
<p>
  <img src="../screenshots/folder-update.png" width="400" alt="更新文件夹中的所有 Git 仓库" />
  <img src="../screenshots/report.png" width="400" alt="仓库活动报告" />
</p>
<p>
  <img src="../screenshots/worktrees.png" width="400" alt="工作树与分支切换" />
  <img src="../screenshots/stashes.png" width="400" alt="贮藏" />
</p>

## 安装

### Windows (Scoop)

```powershell
scoop bucket add branchi https://github.com/mbpcoder/Branchi
scoop install branchi
```

或从[最新版本](https://github.com/mbpcoder/Branchi/releases/latest)下载 `branchi-setup.exe`。

### Linux (Snap)

```bash
sudo snap install branchi --classic
```

### macOS (Homebrew)

```bash
brew tap mbpcoder/branchi https://github.com/mbpcoder/Branchi
brew install --cask branchi
```

Branchi 尚未使用 Apple Developer ID 签名，首次启动前请运行以下命令以允许打开：

```bash
xattr -dr com.apple.quarantine /Applications/Branchi.app
```

或从[最新版本](https://github.com/mbpcoder/Branchi/releases/latest)下载 `branchi-macos.dmg`。

## 更多信息

完整功能说明、从源码构建、代码签名和隐私政策请参阅[英文 README](../../README.md)。

## 许可证

Branchi 基于 [MIT 许可证](../../LICENSE)发布。
