KeyboardStatus Fools 注入版

文件：KeyboardStatusQQ.dylib（文件名/包名沿用早期 QQ 时期，实际不限 QQ）
作用：让任意 tweak 注入不生效或屏蔽越狱插件的 App 也能显示键盘下方快捷键工具条。
      QQ 只是首批实机验证案例；银行类、巨魔安装 App 等均可按同样方式注入。
设置入口：
  1) 打开键盘后，点工具条最右侧齿轮；
  2) 或在打开键盘后、空格下方 dock 区域双指双击（不是在其他界面双击）。
  面板写入目标 App 本地覆盖，优先于系统设置里的原面板；点“清除单独覆盖”恢复跟随系统设置。
日志：
  目标 App 沙盒 Documents / Library/Caches / tmp 下的 KeyboardStatusQQ.log；
  面板底部会显示实际路径，并可点“复制日志到剪贴板”。

使用：
1. 安装载体包后，用 Filza 打开 /var/mobile/Documents/KeyboardStatusQQ/。
2. 用 TrollFools / JailFools 选择 KeyboardStatusQQ.dylib 注入目标 App。
3. 彻底杀掉目标 App 再冷启动。
4. 打开输入框看键盘下方是否有工具条。
