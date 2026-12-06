# STEPView

面向 Apple 芯片 Mac 的原生 STEP 查看器，最低运行版本为 macOS 15。双击 `STEPView.app` 启动，从窗口拖入 `.step` 或 `.stp`，或用 `⌘O` 选择文件。解析和渲染在本地完成，首次构建时需要联网下载依赖。

## 查看模型

| 操作 | 方法 |
| --- | --- |
| 旋转 | 在模型上按住左键或触控板拖动 |
| 平移 | Shift＋拖动，或按住鼠标右键／中键拖动 |
| 缩放 | 触控板捏合或滚动 |
| 适应窗口 | 双击视口，或按 `⌘0` |
| 切换标准视图 | 工具栏的立方体按钮，或按 `⌘1` 至 `⌘7` |
| 切换边线 | 工具栏的虚线方框按钮，或按 `⌘E` |

标准视图的顺序为等轴测、前视、后视、左视、右视、俯视和仰视。窗口右下角以毫米显示模型沿 X、Y、Z 轴的整体范围。

## 从源码构建

在 Apple 芯片 Mac 上准备带 Swift 6.2 或更新版本的 Xcode 或 Command Line Tools，然后运行：

```sh
./build.sh
open build/STEPView.app
```

构建脚本校验并封装 Open CASCADE 及其动态依赖，生成 arm64 应用并进行本地签名。界面使用 AppKit，三维视口使用 Metal。第三方许可随应用存放在 `Contents/Resources/Licenses`。
