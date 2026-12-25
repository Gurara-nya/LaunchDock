# LaunchDock

A native macOS launcher with pinyin search, pinned folders, trackpad gestures and a searchable local clipboard.

LaunchDock 是一个用 SwiftUI 和 AppKit 编写的 Mac 启动器。按 **⌃⌥空格** 呼出，直接输入 `wx` 打开微信，或者输入关键词查找固定文件夹和剪贴板记录。

[下载 2.2.1 · Apple Silicon](https://github.com/Gurara-nya/LaunchDock/releases/download/v2.2.1/LaunchDock-2.2.1-arm64.zip) · [版本说明与校验值](https://github.com/Gurara-nya/LaunchDock/releases/tag/v2.2.1)

## 安装

需要 macOS 26 或更新版本。解压后将 LaunchDock.app 拖到“应用程序”。发布包使用本地 ad hoc 签名，未经 Apple 公证，macOS 可能阻止直接打开。也可以按下方步骤从源码构建。

使用左下角“选项”控制登录启动、手势灵敏度与剪贴板记录。如果系统的 Apps 捏合手势与 LaunchDock 冲突，可在“系统设置 → 触控板 → 更多手势”中关闭 Apps。

## 常用操作

| 操作 | 效果 |
| --- | --- |
| ⌃⌥空格、内建触控板四指捏合 | 呼出启动器 |
| ⌃⌥V | 搜索剪贴板历史 |
| ⌘, | 通过路径固定本机主目录下的文件夹 |
| ↑ ↓ 和回车 | 选择并打开，或重新复制一条历史记录 |
| ⌘↩ | 在访达中定位 |
| ⌘⌫ | 在剪贴板页面删除选中记录 |
| ⌘R | 刷新应用列表 |
| Esc | 返回或收起面板 |

## 数据与权限

- 仅列出标准应用目录中的应用名，按已固定的文件夹名称和路径匹配。没有全盘索引、文件内容检索或磁盘监听器。固定文件夹限定在本机主目录，排除符号链接、外接盘和网络挂载。
- 剪贴板记录默认开启，可暂停或清空。系统询问时，可自行决定是否允许访问。直接复制的文字和图片以 AES-GCM 加密保存在本机，密钥存于钥匙串。记录最多保留 7 天、500 条或 64 MiB。普通文字可能包含未标记的敏感信息，复制前可暂停记录。
- 四指手势使用 macOS 非公开的 MultitouchSupport 接口。系统更新可能影响兼容性，快捷键和程序坞入口可独立使用。

## 本地构建

安装 Apple Command Line Tools 后运行以下命令。

```sh
git clone https://github.com/Gurara-nya/LaunchDock.git
cd LaunchDock
make -j3 build
make test
open dist/LaunchDock.app
```

`make qa` 使用临时目录和独立剪贴板验证界面。测试会在计算器未运行时短暂打开并退出它。`./install.zsh` 会备份并替换“应用程序”中的同名 LaunchDock。
