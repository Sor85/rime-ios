# 韵（Rhyme）for iOS

iOS 输入法，使用 Rime 引擎：主 App 负责设置和 WebDAV 同步，键盘扩展负责输入，两者通过 App Group 共享词库。

## 目录

- `App/`：主 App（SwiftUI）。负责词库同步和模型下载，保存 WebDAV 账号。
- `Keyboard/`：键盘扩展（UIKit）。`KeyboardLayout` 只做纯计算，`KeysView` 处理触控。
- `Engine/`：librime 的 Swift 封装，`Engine/Tests` 在 macOS 上用真实方案运行。
- `Shared/`：两个目标共用的路径和设置。
- 插件：代码在 rhyme-smart-english 仓库，子模块为 `Plugins/smart-english`，由 `scripts/prepare-schema.sh` 放进 `SharedSupport`。同时修改插件时，用环境变量 `RHYME_SMART_ENGLISH=<插件仓库>` 代替子模块。
- `Packages/RimeSync/`：WebDAV 客户端、快照搬运、万象设置和剪贴板同步，不依赖 librime。
- `Reference/`：采集系统原生键盘截图和坐标的独立工程，不随产品发布。
- `docs/`：方案记录。`clipboard-background-sync.md` 记录不弹出键盘也能同步剪贴板的做法、比较过的方案和待查明的现象。

## 命令

| 用途 | 命令 |
| --- | --- |
| 同步测试（真实 WebDAV 服务） | `scripts/test-sync.sh apache`、`scripts/test-sync.sh wsgidav`；测试剪贴板实时送达用 `RIME_WEBDAV=<rhyme-webdav 仓库> scripts/test-sync.sh rime` |
| 预编译词库并测试引擎 | `scripts/prepare-schema.sh` |
| 没有 Xcode 时检查类型 | `scripts/typecheck.sh` |
| 编译 librime | `scripts/build-librime.sh [iphoneos] [iphonesimulator] [macosx]` |

IPA 由 `.github/workflows/build.yml` 构建。推送会取消同一分支上正在进行的构建。手动触发时选择 `build_only`，只构建 IPA，不运行测试。

## 约定

- 名称：“韵”（英文 Rhyme）指输入法本身，“万象”只指输入方案和词库，Rime 只指引擎。包名 `dev.sor85.rime`、App Group、数据目录、同步目录 `Rime/sync` 以及代码中的类型名保留旧名称：改动包名或 App Group 后，系统会当成另一个应用，读不到原有的词库和设置。
- rhyme-mac 把本仓库作为子模块，直接编译 `Shared/WanxiangOptions.swift`、`Shared/Plugin.swift` 和 `Packages/RimeSync/Sources/RimeSync/` 中的部分文件。修改这些文件的路径或类型名之前，要先确认 Mac 端同步修改。
- librime 是进程级单例，只能在一个串行队列上调用；打开期间持有用户词库的文件锁。扩展挂起前必须关闭引擎，否则进程会被系统终止。
- 新旧两个键盘控制器会短暂同时存在，所有 `InputSession` 共用一个队列，`RimeEngine` 打开时先关闭另一个实例。切换 App 时旧键盘可能抢走引擎，所以 `InputSession` 处理按键前要确认引擎仍归自己，否则按键会直接上屏字母。
- librime 读不出方案文件（例如文件描述符不足）时仍返回成功，得到的是空方案，所有按键都会直接上屏字母。`RimeEngine.open` 因此检查 `engine/processors`；`InputSession.send` 发现字母键没有被处理时会重新打开引擎并重试一次。
- 日志由 `EventLog` 写入，`LogView` 合并显示：`keyboard-log.jsonl`（键盘引擎）、`sync-log.jsonl`（词库和设置同步）、`clipboard-log.jsonl`（剪贴板）。
- 键盘日志由键盘写入，只有引擎启动和故障的时间与原因，不能写入按键或输入内容。
- 打开 librime 前必须先拿到词库目录的进程锁（`RimeEngine.acquireLock`）。librime 会把被其他进程占用的词库当成损坏，改名为 `.old` 后新建空库，个人词频会丢失。
- 静态库必须用 `-force_load` 链接。lua、octagram 插件靠静态构造函数注册，普通链接会丢掉它们且不报错。
- 传给 librime 的路径必须是绝对路径，万象的 Lua 脚本会直接拼接。
- App Group 组名在运行时由 `Storage` 读取，侧载工具会改写它，不要直接使用声明值。
- 万象的个性化选项集中在 `Shared/WanxiangOptions.swift`，由 `RimeEngine.open` 应用：运行时开关用 `set_option`，写在方案里的配置在载入方案前改内存副本，都不需要重新部署。新增选项前先用真实引擎确认它在手机键盘上有效果，并在 `Engine/Tests` 的 `testOptions` 中验证。
- 插件由 `Shared/Plugin.swift` 按清单在内存里注册，不需要重新部署。librime 会缓存正在使用的配置，注册前必须检查是否已经注册过。插件设置只保存在本机，不参与同步。
- 与电脑共用的万象设置由 `WanxiangOptions.syncValues` 和 `apply` 转换，名称和取值与 rhyme-webdav 的 `settings/config.go` 一致；合并规则在 `SettingsSync`，与 `settings/settings.go` 一致。修改时两边都要检查。新增选项时，只有电脑上也有同样效果的才加入。
- 万象设置同步的开关是 `SyncService.syncsSettings`，默认关闭，关闭时不联网读写设置，也不显示同步标记。`excludedSettings` 是单独关闭的项，界面在 `Shared/SyncItems.swift`，模糊音的各组作为一项一起开关，新增同步的选项时要一起加入。
- 设置逐项带修改时间。时间为 0 是从未修改过的初始值，不能上传，也不显示同步标记。首次同步时，服务器上没有的项由本机补上，其余采用服务器上的。补上的初始值以小于 `SettingsSync.editTime`（1000）的序号作时间，真正的修改都比它新。基准设备 ID 由 rhyme-webdav 写入 `<同步目录>/wanxiang-primary.txt`，这里只读取，没有这个文件时按先上传的为准。
- 词库自动同步由 `SyncService` 触发：App 回到前台时，以及系统的后台刷新（`refreshTask`，标识要与 `project.yml` 一致）。后台失败只写日志，合并前要检查任务是否已取消，避免挂起时仍持有词库文件锁。
- 模糊音需要单独的拼音索引，由 `RimeEngine.buildPrism` 在设备上生成到用户目录。`user_dict` 仍是 `wanxiang`，不影响词库互通。
- `scripts/user_predict.patch` 修改了万象的 `user_predict.lua`：让联想和上下文调频同时生效，并在繁体下按转换前的词学习；手机上的数字由键盘直接上屏，不经过引擎，所以另加了 `user_predict_number` 开关，由 `InputSession.insert` 告知光标前是不是数字，供“数字后量词优先”使用。升级万象时要重新核对。
- 键盘的尺寸和颜色以 `Reference` 的采集结果为准，不凭印象调整。真机与模拟器不一致时以真机截图为准，例如小写字母的基线。
- 键盘高度固定，按键始终按底边对齐原生。系统有时会在扩展上方多留 17pt，扩展读不到也去不掉，不要再根据临时高度、通知等线索推断并扣减：换一个宿主 App 就会判断错，使候选栏被压扁。数值由宿主进程里的 UIKit 计算（`+[UIKeyboardImpl shouldPadTopOfKeyboardForOrientation:]` 为真时加 `24 − keyplanePadding`，系统布局尚未载入时为 0），依据都在宿主 App 的内存里，扩展没有接口能修改。
- 上述 17pt 常见于键盘没有收起就切换 App 之后，离开前已经收起则不出现。`KeyboardSettings.dismissOnAppSwitch` 因此在底边上滑或宿主失去活跃状态时收起键盘，默认关闭。真机（iOS 27.3）已确认有效；iOS 27.2 模拟器中键盘会收起，返回后仍多 17pt，所以不能用模拟器判断这个开关是否有效。
- 浅色键帽的颜色来自 `KeyFillView` 的滤镜，结果略超纯白，截图会截断到 255，不能靠截图判断颜色是否一致。要验证滤镜是否生效，可临时把底色改成黑色，生效时键帽仍是白色。
- 键帽的滤镜要取到背后的底色才有颜色。`KeysView` 和它的上级视图整体改变透明度时，必须关闭 `allowsGroupOpacity`，否则淡入淡出期间键帽会消失。
- `Shortcuts/` 中的两个快捷指令由 `scripts/build-shortcut.sh` 生成，不要手改。修改 `SyncCodeIntent`、`SyncClipboardIntent` 的名称或参数名后要重新生成。只能在 macOS 27 以上签名，旧系统会丢掉 `WFWorkflowTriggers`。
- 数字页和符号页点按后是否返回字母页，以 `Reference` 的 `testPageReturn` 和 `testPageReturnNine` 实测为准，规则在 `KeyboardPage.returnsToLetters`。
- 展开候选的动画按 `Reference` 的 `testExpandAnimation` 录像还原：0.25 秒，一行候选滑到网格位置，其余各行随下边缘露出，按键淡出。`CandidateBar` 始终占满展开后的范围，收起时靠 `point(inside:)` 把下方的触摸留给按键。
- 触发范围以 `Reference` 中 `testTouchAreas` 的逐点实测为准。系统会丢掉落在扩展全透明像素上的触摸，所以可触摸区域必须垫 `UIColor.touchable`，不能改回透明。
- 键盘扩展只有剪贴板同步会联网。账号经 `ClipboardAccess` 放进以 App Group 命名的钥匙串分组，只在用户打开开关时存在，关闭后立即删除；不要写进共享容器的文件，也不要用于其他功能。
- 剪贴板只有 `<同步目录>/clipboard.txt` 一个文件，是“只写本机设备目录”的唯一例外。规则与 rhyme-webdav 的 `mirror/clipboard.go` 一致，修改时两边都要检查。状态文件和日志只能记录摘要，不能记录原文。实时送达依靠 rhyme-webdav 的长轮询（`Prefer: wait=秒数`），其他服务器没有返回 `Preference-Applied` 时按间隔检查。
- 短信验证码由快捷指令交给 `SyncCodeIntent`，在后台的主 App 进程中运行。后台不能读写 `UIPasteboard`，所以只上传，不改动 `clipboard-state.json`。识别规则在 `VerificationCode`，调整时把出错的短信改写后加进 `VerificationCodeTests`，不要提交真实验证码。
- 循环运行的快捷指令通过 `SyncClipboardIntent` 调用 `ClipboardSync.exchange`，剪贴板由快捷指令读写。后台读不到 `changeCount`，只能比较摘要，状态存在 `clipboard-state.json` 的 `shortcut` 中。键盘可能同时在同步，所以每次联网后都要重新读取状态，并用 `synced` 告诉键盘哪些内容不是新复制的。动作报错会让循环停止，断网时要正常返回。
- 剪贴板同步记录由 `EventLog` 写入 `clipboard-log.jsonl`，键盘和主 App 都会追加。只写时间、方向和结果，连内容长度也不写。引擎测试编译 `Shared/` 时没有 `RimeSync` 模块，依赖它的代码不要放进 `Shared/`。
- 读取 `UIPasteboard` 的内容可能弹出系统询问并阻塞，不能放在主线程；先比较 `changeCount`，没有变化就不读取。
- 依赖版本以提交号或 SHA-256 锁定在脚本里；升级内置组件时同步更新 `Resources/THIRD_PARTY_NOTICES.txt`。
- 内置方案固定为万象标准版，26 键（`wanxiang`）和 9 键（`wanxiang_t9`）都必须写入 `wanxiang.userdb`，这是与 PC 端互通的前提。升级万象后要确认 `Engine/Tests` 中的 PC 端兼容测试仍然通过。

## 数据安全

- 词库同步只写入本机设备目录，不修改、不删除其他设备的快照；`WebDAVClient` 不提供删除接口。
- 设备 ID 是服务器上的目录名，修改后旧目录会变成一台多余的设备。显示名称另存在设备目录的 `device-name.txt`，rhyme-webdav 的网页和电脑端读写同一个文件，格式和长度限制要保持一致。
- 引擎不写日志文件，避免在设备上留下输入内容。
