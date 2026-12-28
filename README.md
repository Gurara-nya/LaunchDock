# LaunchDock

A native macOS launcher with pinyin search, recently installed apps, pinned folders, trackpad & touchscreen gestures and a searchable local clipboard.

LaunchDock 是一个用 SwiftUI 和 AppKit 编写的 Mac 启动器。按 **⌃⌥空格**、触控板四指捏合或触屏四/五指捏合呼出，直接输入 `wx` 打开微信，或者快速找到最近安装的应用、固定文件夹与剪贴板记录。

[下载 2.3.0 · Apple Silicon](https://github.com/Gurara-nya/LaunchDock/releases/download/v2.3.0/LaunchDock-2.3.0-arm64.zip) · [版本说明与校验值](https://github.com/Gurara-nya/LaunchDock/releases/tag/v2.3.0)

## 安装

需要 macOS 26 或更新版本。解压后将 LaunchDock.app 拖到“应用程序”。发布包使用本地 ad hoc 签名，未经 Apple 公证，macOS 可能阻止直接打开。也可按下方步骤从源码构建。

使用左下角“选项”控制登录启动、手势灵敏度、系统手势防冲突、最近安装栏目、渲染模式与剪贴板记录。

## 常用操作

| 操作 | 效果 |
| --- | --- |
| ⌃⌥空格、触控板四指捏合、触屏四/五指捏合 | 呼出启动器（展开手势可收起） |
| 触屏单指上下拖滑 | 流畅滚动应用网格与搜索结果（含惯性减速与边缘回弹） |
| 触屏单指左右滑 / 触控板双指横滑 | 切换应用页与剪贴板历史 |
| 触屏长按应用/文件夹/剪贴板条目 | 呼出快捷菜单（置顶、排序、访达定位、删除） |
| ⌃⌥V | 搜索剪贴板历史 |
| ⌘, | 通过路径固定本机主目录下的文件夹 |
| ↑ ↓ 和回车 | 选择并打开，或重新复制一条历史记录 |
| ⌘↩ | 在访达中定位 |
| ⌘⌫ | 在剪贴板页面删除选中记录 |
| ⌘R | 立即强制刷新应用列表（平时每次打开也会自动后台刷新） |
| Esc / 触屏右上角关闭按钮 | 返回或收起面板 |

## 触屏、自动刷新与性能优化

- **最近安装栏目与打开自动刷新**：按应用写入目录的实际安装时间（`addedToDirectoryDate`）自动呈现最近安装的 5 个用户应用，方便新装软件后一眼找到（可在“选项”中开关）。每次打开面板时在后台低开销自动扫描应用变更，无变化时不触发重绘。
- **原生 HID 触屏手势与防重叠**：通过公开 IOKit HID Digitizer 接口自动识别内建与外接多点触屏，按物理毫米尺寸归一化为与触控板一致的手势尺度，内置低延迟平滑滤波与四/五指无缝衔接、手掌防误触及热插拔。默认自动屏蔽系统自带的捏合展开 Apps 手势（并在面板展开期间临时屏蔽展开显示桌面），退出或关闭开关时自动还原系统原设置。
- **无裁剪纯 GPU 动效与自适应渲染**：窗口自带四周透明动画留白（bleed margin，外缘点击透传），捏合飞入缩放、位移与弹簧回弹全程无圆角裁切；自动识别 GPU 类型——在 Apple Silicon 上保持原生 macOS 26 液态玻璃效果，在转译 Metal GPU（如 TurnipMetal）上自动启用轻量半透明材质、硬件图层圆角裁剪与纯 GPU Core Animation 动效（零 `NSWindow.alphaValue` 逐帧 IPC）。
- **原生硬件平铺网格与图标缓存**：主页应用网格采用原生 AppKit 硬件平铺 `NSScrollView` + 脏区域 CoreGraphics 绘制，后台按屏幕像素尺寸预降采样缓存 `CGImage` 图标，支持 120Hz 单指触控惯性滚动、边缘橡皮筋回弹以及主页与剪贴板历史之间的跟手滑动切换。

## 数据与权限

- 仅列出标准应用目录中的应用名与安装时间，按已固定的文件夹名称和路径匹配。没有全盘索引、文件内容检索或磁盘监听器。固定文件夹限定在本机主目录，排除符号链接、外接盘和网络挂载。
- 剪贴板记录默认开启，可暂停或清空。系统询问时，可自行决定是否允许访问。直接复制的文字和图片以 AES-GCM 加密保存在本机，密钥存于钥匙串。记录最多保留 7 天、500 条或 64 MiB。普通文字可能包含未标记的敏感信息，复制前可暂停记录。
- 触控板四指手势使用 macOS 非公开的 MultitouchSupport 接口，触屏手势使用系统 IOKit HID 接口。快捷键和程序坞入口可独立使用。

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
