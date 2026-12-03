# Windows 强制更新 Flat White / Flat Dark

1. 完全退出 TeamSpeak 3（包括托盘图标），并关闭 TS3 附加组件安装器。首次安装请先打开 TS3 完成初始化，再退出。
2. 将 `Update-Flat.cmd` 和 `Update-Flat.ps1` 放在同一个文件夹，双击 **`Update-Flat.cmd`**。
3. 输入 `1` 选深色，或输入 `2` 选浅色。脚本会下载 [GitHub 最新正式发行](https://github.com/mmk-1010/ts3-theme-flat-white/releases/latest)，校验后直接覆盖并应用主题、图标包和共用的界面插件。完成后重新启动 TeamSpeak 3。

不比较本地版本号，同版本也会覆盖。不会安装、覆盖或切换音效，不会删除另一配色，也不会重置窗口布局或修改书签、身份、聊天记录和其他附加组件。适用于 Windows 10/11 上的 TeamSpeak 3 x64；不需要管理员权限或额外工具。

## 预览和自定义配置

```bat
Update-Flat.cmd -Theme Dark -Preview
Update-Flat.cmd -Theme White -ProfileRoot "D:\TS3Profile"
```

`-Preview` 会下载并校验所选发行包，但不改 TeamSpeak 配置。默认使用 `%APPDATA%\TS3Client`；设置了 `TS3_CONFIG_DIR` 时使用其指向的目录，也可用 `-ProfileRoot` 显式指定便携版或其他配置目录。
