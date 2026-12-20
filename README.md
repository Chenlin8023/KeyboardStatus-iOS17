# KeyboardStatus-iOS17

「键盘下方状态」（`com.wacljcr.keyboardstatus`）iOS 17 增强工程：第三方键盘工具栏扩展 + **Fools 按应用注入版**（不限 QQ）。

> 原版插件作者：wacljcr。本仓库只包含兼容扩展与注入版源码，不包含原版闭源二进制；
> `KeyboardStatusEnhance/build.sh` 需要自备原版 1.4.48 rootless deb 作为输入。

![QQ 实机效果](docs/qq-keyboard.jpg)

## 组件

### 1. `KeyboardStatusEnhance/` — 原插件增强（rootless）

生成 `KeyboardStatusExt.dylib`，合并进原版 `KeyboardStatus 1.4.48`，输出 `1.4.48-3` rootless deb。

- 修复普通 App 键盘上叠加无作用占位遮罩：只在 `UIInputViewController.textDocumentProxy != nil` 的真实键盘扩展里挂工具条
- 新增第三方键盘扩展工具栏：微信键盘（`wxkb_plugin` / `com.tencent.wetype.keyboard`）、搜狗输入法等
- 支持操作：剪切、复制、粘贴、光标左右移、短删、全删、收起键盘、切换输入法（按原设置面板的开关/排序生效）
- 诊断日志：`/var/mobile/Library/KeyboardStatusExt.log`

构建（WSL2 + Theos + clang 19）：

1. 把原版 `com.wacljcr.keyboardstatus_1.4.48_iphoneos-arm64.deb` 放到
   `KeyboardStatusEnhance/vendor/`（该目录不随仓库分发）
2. 运行：

```bash
MSYS_NO_PATHCONV=1 wsl.exe -d Ubuntu-22.04 -- bash /mnt/d/.../KeyboardStatusEnhance/build.sh
```

可通过 `ORIG_DEB=...` 指定原版 deb 路径，`OUT_DEB=...` 指定输出路径。

### 2. `KeyboardStatusQQ/` — Fools 注入版（不限 QQ）

独立 Fat `arm64 + arm64e` 动态库 `KeyboardStatusQQ.dylib` + 载体 deb
（`com.wacljcr.keyboardstatus.qq`，包名沿用早期 QQ 测试 id 以保持升级链，实际不限 QQ）。

- **免 CydiaSubstrate**，纯 ObjC runtime swizzle；适用于任意越狱插件不生效 / 被 roothide 黑名单屏蔽的 App：QQ、银行类、巨魔安装 App 等
- 工具条挂在系统键盘 `UIKeyboardDockView`；背景透明以匹配键盘 dock 原生外观
- 支持：全选、剪切、复制、粘贴、光标左右移、文首/文末、短删、全删、撤销、收起键盘、切换输入法
- 隐藏地球键：隐藏 `UIKeyboardDockView` 最左侧 `UIKeyboardDockItemButton` 并禁用点击
- **目标 App 内设置面板**：
  - 打开键盘后，点工具条最右侧齿轮；
  - 或在打开键盘后、**空格下方 dock 区域双指双击**（不是在其他界面双击）
- 设置面板可调：按钮开关/排序、图标/文字样式、字号、间距、左右偏移、上下抬高；写入目标 App 本地覆盖，可一键清除覆盖跟随系统设置
- 日志：目标 App 沙盒 `Documents / Library/Caches / tmp` 下的 `KeyboardStatusQQ.log`；面板底部显示路径，并可「复制日志到剪贴板」

使用：

1. 安装载体 deb 后，在 Filza 打开 `/var/mobile/Documents/KeyboardStatusQQ/` 取 `KeyboardStatusQQ.dylib`
2. 用 TrollFools / JailFools 把 `KeyboardStatusQQ.dylib` 注入目标 App
3. 彻底杀掉目标 App 再冷启动

构建（WSL2 + Theos + clang 19）：

```bash
MSYS_NO_PATHCONV=1 wsl.exe -d Ubuntu-22.04 -- bash /mnt/d/.../KeyboardStatusQQ/build.sh
```

产物默认输出到仓库上级 `release/`（不存在则输出到 `KeyboardStatusQQ/out/`）。

## 已发布到越狱源

- 源站：https://chenlin8023.github.io/
- 原插件：https://chenlin8023.github.io/depictions/com.wacljcr.keyboardstatus/index.html
- Fools 注入版：https://chenlin8023.github.io/depictions/com.wacljcr.keyboardstatus.qq/index.html

## 目录

```
KeyboardStatusEnhance/   第三方键盘扩展（合并进原版 1.4.48 → 1.4.48-3）
KeyboardStatusQQ/        Fools 注入版 dylib + 载体包（0.1.1）
docs/                    实机截图
```
