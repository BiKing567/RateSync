# 双播只读探针

这个探针独立于 RateSync，仅供真机验证。它用 [Core Audio process tap](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps) 读取指定播放器在 Mac 默认输出设备上的单个输出流。探针不改采样率、位深、默认输出或播放状态，不保存或上传音频，仅输出文字判定。它不会被 RateSync 的 Xcode 目标或发布脚本打包。

需要 macOS 15 或更新版本及 Xcode。使用探针时先退出正在运行的 RateSync，避免主程序的自动切档干扰测试。将待测 DAC 设为 Mac 的默认输出设备。

在项目目录通过终端构建并查看当前路由：

```bash
probe="$(bash Tools/ProcessTapProbe/build.sh)"
"$probe" list
```

查询路由不会打开音频检测。启动检测后 macOS 可能会请求仅录制系统音频的权限。只在同意后继续，结束后可以在系统设置里撤销。若读不到有效采样，结果保持 `unknown`。设备有多个输出流时，在播放器名称之后指定流编号，从 0 开始。

1. 网易云先播 25 秒，再让 QQ 音乐播放，两边继续播放。运行 `"$probe" netease`，预期显示 `sustained-output`。
2. 反过来运行 `"$probe" qq`，预期相同。两轮都选一段持续有声的音乐，并让先播的播放器在检测期间保持播放。
3. 暂停先播的播放器，再启动另一个，探测暂停的播放器。然后暂停音乐，只播 B 站，再探测网易云。都应为 `unknown`，且 DAC 显示的采样率和位深不变。
4. 检测开始后换默认输出设备，预期显示 `invalidated`。如果换设备前检测已结束，重试这一步。

每次检测约 5 秒。探针按 0.25 秒窗口检查有效音频，最后有至少连续 2 秒的有声窗口才报告 `sustained-output`。有声窗口要求至少约 70% 的有效帧位于 RMS 不低于 −55 dBFS 的音频块；缺帧、静音或持续时间不足都会中断连续计时。DAC、输出流格式或目标播放器路由变化会使整次检测作废。这个结果可以证明输入含持续非静音信号，不能区分音乐和较长的提示音，也不能确认曲目或授权 RateSync 写格式。
