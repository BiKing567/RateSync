# Beta 真机验收

3.3.0 Beta 2（构建 50）的 300 毫秒时序已通过回放：Apple Music 暂停且漏通知、仍保留输出流时零写入；同样的时序下继续播放，只写一次 96 kHz。回放使用模拟设备。下面两项需在同一台真实 DAC 上完成。

## 准备

- 记录测试构建、macOS、DAC 型号和连接方式。固定默认输出和 RateSync 控制的设备，确认 DAC 支持 44.1 与 96 kHz。
- 使用本地 DAC 验收包时，从 `~/Library/Logs/RateSync/RateSync-debug.log` 读取对应时间段的写入日志。该包记录最近 12 小时，公开构建默认不写这份文件。
- 每轮记录起止时间、DAC 起始及结束的采样率和位深。用日志中的 `APPLYING rate`、`[MultiPlayer]` 切档记录与 DAC 显示交叉核对。日志中的写入尝试不等于硬件成功切换。

## 两个验收场景

1. 暂停网易云，等输出稳定，再连续播放数个 B 站视频。预期 RateSync 对该 DAC 的采样率和位深零写入，DAC 显示保持原档。
2. 在 Spotify 原生客户端播放到 DAC 显示 44.1 kHz，暂停 Spotify，再播放 Apple Music 的 96 kHz 立体声无损曲目。关闭 Atmos 和歌曲转场。预期只写一次目标格式，DAC 从 44.1 切到 96 kHz，中间没有其他档位。位深以 DAC 支持的格式为准。

## 转正式版的条件

- [ ] B 站用例在真实 DAC 上零写入，采样率和位深保持原档。
- [ ] Spotify 到 Apple Music 的交接只写一次，DAC 跟到 96 kHz。
- [ ] Beta 期间没有新的可复现误写。

## 已知限制

网易云和 QQ 同时占用同一 DAC，而后台播放状态无法独立确认时，RateSync 会保持原档。独立的[只读探针](../Tools/ProcessTapProbe/README.md)尚未接入 RateSync；只有真机双播和暂停留流对照都通过后，再决定是否接入。
