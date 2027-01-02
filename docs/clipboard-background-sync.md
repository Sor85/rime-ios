# 剪贴板后台同步方案

键盘弹出期间的同步继续保留。不弹出键盘时，由循环运行的快捷指令同步，已经实现，还没有在真机上验证。

## 待查明的现象

测试版本为提交 8c037d1，真机为 iOS 27.3。

- 用户反馈，没有弹出“韵”键盘时大部分情况下也能同步，少数情况不行，原因未知。
- 从代码看，`KeyboardViewController.stopSession` 会在键盘消失或宿主退到后台时取消同步。
- 可能的原因，都没有验证：
  1. 粘贴前点按输入框时键盘弹出，当场完成了同步。
  2. 键盘收起后系统没有调用 `viewWillDisappear`，扩展进程也没有挂起，同步仍在运行。进程何时挂起由系统决定，可以解释时灵时不灵。
- 区分方法：收起键盘并等待 1 分钟，然后分别测试两个方向。
  - 手机到电脑：在网页上长按复制，全程不点输入框，看电脑能否粘贴。
  - 电脑到手机：电脑复制后等 10 秒，手机打开飞行模式并关闭 Wi-Fi，再点输入框粘贴。
- 若确认是第 2 种，先记录 `viewWillDisappear`、宿主前后台通知和每次同步的时间。

## 系统限制

后台 App 可以联网，但不能读写系统剪贴板。[tether 的真机记录](https://github.com/zackb/tether/blob/HEAD/docs/BLUETOOTH.md)中，读取报 `PBErrorDomain` 10，写入报 11。

## 选定的方案：循环运行的快捷指令

主 App 用 App Intents 提供“同步剪贴板”动作，`openAppWhenRun` 为 false。剪贴板由快捷指令读写，App 只负责网络和去重：

1. 获取剪贴板。
2. 把内容交给“同步剪贴板”动作。
3. 动作返回了新内容时，写回剪贴板。
4. 等待约 1 秒后重复。

实现要点：

- 动作收到的是文字，没有 `changeCount`，改用摘要判断本机内容是否变化，所以连续两次复制相同的文字只上传一次。现有规则不变：两边都有新内容时以本机为准，状态文件只保存摘要。
- 键盘和快捷指令可能同时运行，每次联网后都重新读取 `clipboard-state.json`。
- 剪贴板中是图片时只传类型名称，避免被服务器上的文字覆盖。类型名称随系统语言变化，由快捷指令用样本取得。
- 网络错误在动作内部处理并正常返回，否则整个快捷指令会中止。
- 账号沿用 `ClipboardAccess`，不写进快捷指令。

已知限制：

- 锁屏后多半会停止，SyncClipboard 的作者确认[无法解决](https://github.com/Jeric-X/SyncClipboard/issues/565)。可以尝试用“打开某个 App 时”自动化重新启动。
- [运行其他快捷指令](https://github.com/Jeric-X/SyncClipboard/issues/133)可能使它中断。
- 快捷指令很可能看不到密码管理器的保密标记，密码可能被上传。
- 持续运行会增加耗电，需要在真机上测量。

## 比较过的其他做法

| 做法 | 项目 | 没有选用的原因 |
| --- | --- | --- |
| 画中画小窗 | [PastePal](https://docs.indiegoodies.com/pastepal/iOS/background-monitoring)、[Octoclip](https://octoclip.app/whats-new/1.17.0/) | 屏幕上一直有小窗；能否在后台写入剪贴板没有资料 |
| 单次运行的快捷指令 | [UniClipboard](https://github.com/UniClipboard/UniClipboard/pull/2660) | 每次都要手动触发，可作为循环方案不可用时的替代 |
| 静音音频保活 | [cpsync](https://github.com/Oasuta-Lab/cpsync)、[Clip](https://github.com/rileytestut/Clip) | 两个项目对后台能否直接读取的说法不一致，没有验证 |
| 通知后点按打开 App | [tether](https://github.com/zackb/tether/pull/387) | 每次都要点按，且只支持电脑到手机 |
