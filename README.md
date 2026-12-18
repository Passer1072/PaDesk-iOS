# PaDesk · iPhone 0.2.9

SwiftUI 客户端面向 iOS 17 及以上版本。首次启动时填入你信任的 PaCore HTTPS 域名，例如 `https://core.example.org`，确认后使用独立账号登录。示例域名不可用。本项目不提供公共账号或托管服务。不同服务器的身份、会话和文件分开保存。

## 0.2.9 的变化

- 在会话中直接显示发送端生成的小图。小图随消息加密，最长边 384 像素且 JPEG 最多 16 KiB。旧消息和不适合生成小图的附件仍显示文件卡片。轻点接收原图，接收完成后再点图片即可放大，双击或双指缩放，点「关闭」返回。长按图片或文件打开操作菜单。
- 直连默认向 Windows 请求 1080p 60 帧，可选 2K 60 帧。实际帧率受采集、编码、协商、网络和设备能力影响。可在「画面与控制」检查解码帧率、抖动、缓冲和丢帧。
- 每次由同账号 Windows 主机确认。直连建立失败后，新版主机和 iPhone 分别直连升级后的 PaCore 网桥，手机显示「PaCore 交互」。网桥转发端到端加密的变更区域和控制数据，适合看文字和操作。远控的 HTTPS 隧道只交换授权和连接信息。两端任一端无法连到网桥时会停止并提示重试，不会经隧道发送画面、键盘或指针。网络恢复后需手动恢复控制。
- 覆盖安装请沿用原 Apple 账号、应用标识和扩展配置，保留旧版数据及设备密钥。

## 安装到 iPhone

1. 如有 [Release](https://github.com/Passer1072/PaDesk-iOS/releases) 标准版 IPA，核对 SHA-256 后保存到 iPhone 文件 App。IPA 仍需使用自己的开发签名。源码 ZIP 不能直接安装。
2. Windows 用户可依照下文安装 AltStore Classic。进入 My Apps，点加号选择已保存的 IPA。按设备提示完成信任和开发者模式设置。仅在可信的本地签名工具中完成个人账号验证。请勿把 Apple 密码、签名证书或配对文件传给项目维护者。
3. 新设备须在原设备上逐组核对指纹并批准。第一次测试请保持两端前台，用小文件双向验证。
4. 只想使用网页版时，请在 Safari 打开你自己部署的网页端，选择「分享 → 添加到主屏幕」，启用「作为网页 App 打开」。从主屏幕图标启动后再登录。[Apple 操作说明](https://support.apple.com/zh-cn/guide/iphone/iphea86e5236/ios)

## 构建与侧载

0.2.9（6）的账号组件目标为 iPhone 真机 arm64，不支持模拟器。请先准备 Rust 的 rustup，再在 macOS 项目根目录运行 `bash account/ios.sh`。脚本会安装锁定的 Rust 工具链和 iPhone 目标，构建 `account/lib/libpadesk_account.a`。首次构建需联网下载依赖。如需同时运行 Mac 本地账号测试，请改用 `bash account/ios.sh --with-host-tests`。

本地编译需要 macOS、[Xcode](https://developer.apple.com/xcode/system-requirements/) 和 [XcodeGen 2.49.1](https://github.com/yonaskolb/XcodeGen/releases/tag/2.49.1)。进入本目录，在终端选择以下一条命令。首次准备会从 GitHub 下载两份固定版本的框架并校验 SHA-256。不会上传源码或调用 Apple 账号接口。

~~~sh
bash account/ios.sh                  # 用 Rust 构建本地账号验证静态库
bash scripts/setup.sh                 # 生成 PaDesk.xcodeproj
bash scripts/build-ipa.sh             # 主应用，.build/standard/PaDesk-standard.ipa
bash scripts/build-ipa.sh --share     # 含系统分享，.build/share/PaDesk-share.ipa
~~~

私有仓库的授权维护者也可在 Actions 里手动启动 PaDesk iOS 工作流，默认只构建主应用，勾选 share 可包含分享扩展。工作流只接受私有仓库 main 分支手动触发，以当前仓库的 contents 写权限创建私有草稿，免用 Actions 制品存储。构建不需要 Apple 账号。运行前请核验分支、提交，以及私有 macOS 构建的剩余额度。`--prepared` 仅适用于已带有两个依赖 ZIP、标准版 Xcode 工程及校验表的离线包。

这两种 IPA 都仅带本地 ad hoc 签名，需要重新签名方可安装。先用主应用版验证登录和文件归档。需要接收系统分享时再启用分享扩展版。不要在两次安装之间更换开发团队或故意随机化 Bundle ID，避免设备密钥无法访问。

1. 推荐 Windows 侧使用 [AltServer 与 AltStore Classic](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows)。Windows 按当前官方文档安装 Microsoft Store 版 iTunes，首次通过 USB 配对，启用 Wi-Fi 同步。导入 IPA，若安装分享版选 Keep App Extensions。第 5 至 6 天在同一局域网或 USB 连接下使用 [Refresh All](https://faq.altstore.io/altstore-classic/your-altstore) 并核对有效期。自动刷新没有保证。
2. 有可用 Mac 时也可以在 Xcode 里打开工程，选择自己的免费 Personal Team，必要时将 Bundle ID 改为自己可注册的唯一 ID，直接向自己的 iPhone 运行。如果使用分享版，两个 Target 都需注册并勾选同一个 App Group，修改项目 PADESK_GROUP 以匹配实际值。账号和应用 ID 保持稳定。若 App Group 无法下发，退回主应用版，仍可使用相册和文件导入。

[Apple 免费个人团队](https://developer.apple.com/help/account/basics/about-your-developer-account/) 配置文件有效期 7 天，最多 10 个 App ID 和 3 台设备。扩展额外消耗 App ID，见 [AltStore App IDs](https://faq.altstore.io/altstore-classic/app-ids)。当系统要求开启 [开发者模式](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device) 时请评估安全提示。没有永久免续签功能，也不需要安装越狱组件。本工程没有引入付费 TURN、APNs、VPN、后台常驻或远端签名服务。独立 Windows 和家庭 Linux 无法完成苹果 SDK 构建。

## 客户端行为

- 账号与设备密钥绑定。已启用 OPAQUE 的 PaCore 使用设备持有证明及本地密码验证流程。协商后不回退。未提供新协议的旧核心仍使用原 HTTPS 密码登录。私钥、存储密钥和会话令牌使用仅限本机且解锁后可访问的 Keychain。新设备须核对完整指纹。退出会保留设备身份和本机加密副本。
- 默认夜航。进入会话先读本机最近 40 条，再按索引补缺。账号内已批准且持有授权密钥的设备共享历史及已读状态。草稿和待发任务保留在本机。后台暂停，重新进入前台后继续分批同步。聊天搜索覆盖已保存在本机的内容。
- 在「我的 → 存储管理」切换本机和云端。本机使用加密 SQLite，不设置自动清理上限，仍受设备剩余空间限制。云端聊天记录预留默认为账号总额的三分之一，最多 500 MB，满后按时间滚动。可预览调整或清理范围。清理云端不会删除本机记录。私人云盘内「清理聊天附件」只处理文件。
- 本机支持导出、导入同账号的加密备份，扩展名为 .padesk-backup。备份包含消息和附件清单，文件原件需另行保存。设备重新获准、云盘密钥解锁后才可导入。撤回状态优先。缺失的记录可经已批准的本人设备直接补齐，好友不参与。
- 「远程下线」会保留设备授权。「删除设备授权」要求设备重新申请。全部设备丢失时，从新设备申请恢复，管理员核对指纹批准后须在 10 分钟内用原密码在申请设备重新登录。前提是已建立加密恢复包。管理员可在「我的 → 账号安全」生成一次性应急码，请离线保管。
- PhotoKit 读取选中的原始资源，Live Photo 配对影片和 RAW 可分别排队。iCloud 原件可能需要下载，访问受限时请在照片权限中加入所选项目。不会自动降质转码。文件夹拒绝符号链接、路径穿越和不安全跨平台名称。上限 10,000 项、50 GB，实际受账号配额和设备空间限制。
- 聊天里选择文件、文件夹、照片或粘贴附件后，先在当前会话的待发区查看和移除。按「发送」才向接收设备发出邀请。第一项携带附言和引用。切换设备或重启后，未发送附件仍保存在原会话。云盘上传和已暂停任务独立。
- 按 4 MiB 分块，将带随机 nonce 和认证标签的密文先写入本机，失败后检查已确认的块号再恢复。优先通过 WebRTC 向家庭 PaCore 归档。若核心支持，且网络原因导致初始连接无法建立，最大 2,000,000 字节的单块非视频文件可经 HTTPS 以密文传输。权限拒绝、校验失败、用户暂停及上传后未收到确认均不触发此路径。没有可用路径时保留任务供重试。
- 在前台传输，进入后台暂停。后台不会持续监听 WebRTC。重启后可手动恢复任务。接收端核对密文 SHA-256、XChaCha20-Poly1305 标签和逐文件 SHA-256。保存后的本机副本仍是密文，预览、导出才创建受保护的私有临时文件，导出需额外可用空间。
- 分享扩展只暂存有系统文件保护的原始内容，不读取设备密钥和会话。回到主应用点「待分享」，核对接收设备再发送。扩展兼容 AltStore 重签时提供的 ALTAppGroups，仍需真机验证。[项目实作](https://github.com/altstoreio/AltStore/blob/develop/AltStore/Operations/ResignAppOperation.swift) 和 [NSItemProvider 临时文件生命周期](https://developer.apple.com/documentation/foundation/nsitemprovider/loadfilerepresentation%28fortypeidentifier%3Acompletionhandler%3A%29) 可供核查。
- Windows 远控仅允许同账号受信设备。每次须经主机明确批准。可选择仅查看或申请操作，失焦、打开聊天或退出释放输入。实现了协商式 trickle ICE、H.264 接收和 Metal 显示，以及 JPEG 分片回退。顶部计数是解码统计，2K/60 仅是可选请求上限。未测实际帧率和延迟。iPhone 不提供跨应用输入注入或无人值守控制。

## 聊天附件直传

当 PaCore 支持文件邀请时，聊天里的图片、语音、文件和文件夹使用单文件同意。发送方按「发送」，原目标设备再点卡片或「接收」，双方才会为这个文件尝试直连。阅读消息、查看文件清单或切换设备都不会自动下载。直连会向对方提供网络地址，已知地址和保存的副本无法收回。单文件同意不会开启长期设备直连、远控或云盘权限。

- 双方在线时可一直等待。发送方点「立即发送」、对方离线或直连建链失败时，改用自建 PaCore 加密归档。归档后仍须点击接收。超出文件配额时仅直连，不预占云端空间。直连成功且容量足够时仍会自动保留一份云端副本。接收成功指文件已完整校验，与消息已读、云端已归档、导出到「文件」相互独立。
- 接收方可在归档前拒收，发送方可在分配空间前取消发送。权限拒绝、文件校验错误、暂停、取消均不会主动转云。退到后台会暂停。回前台后会重新检查待发邀请，手动暂停和重启后的接收任务需手动继续。重新传输时沿用原消息和文件编号。
- 直连使用 `padesk-files-v1` 有序可靠通道，从首个分块开始，空文件直接校验清单。发送前每块都向 PaCore 核对原消息和设备授权。仅上传输所需的密文和块信息，不传递会话令牌或密钥。旧版 PaCore 和旧任务继续使用以下归档流程。

### 旧版聊天附件

同一账号的设备须先获得批准。好友需分别在对应设备详情页核对公钥指纹，再选择「允许与此设备直连」。一方申请时只能走归档。两方均确认后，可交换局域网和公网候选地址。设备详情页可随时撤销。撤销会先在本机停止此设备的直传，再向服务器更新。

- 支持 `files-direct-v1` 的在线双方可在前台尝试加速多块聊天附件。首次读取不等候 ICE，归档和直连协商并行。归档可用时，小文件或建连较慢的传输可能全部走归档。未绑定聊天消息的云盘下载、旧任务和缺失授权字段的好友使用归档。
- 发送方仅为最近成功投递、收件设备当时满足权限及在线要求的聊天附件保留内存索引，最多 16 项，最长 30 分钟。接受连接前和发送每块前都向 PaCore 核验原消息、归档、设备方向和权限。数据由已加密的本机快照重新加密产生，不重新打开相册或外部文件路径。
- 单独的有序可靠数据通道 `padesk-files-v1` 一次请求一块，二进制帧最多 16 KiB。建连期限 8 秒，等候单块回应最多 12 秒。只交换经筛选的数字 UDP 地址，可用 Cloudflare STUN 发现公网映射。此通道不传输会话令牌或文件密钥，也没有控制、媒体轨道或付费中继。
- 断流、授权变化或块认证失败时丢弃未验证块。归档仍可读才可续传。PaCore 拒绝或找不到文件时，不用直传绕过限制。切至后台、断开控制链路或退出会清除本机发送索引，并关闭直连。撤销时，已发送的数据仍可能在途中。

## 验证

0.2.7 支持账号好友同步。轻点好友可展开并进入上次使用的设备。好友名字优先显示个人备注，未设置时使用用户名。头像上的未读数合计该好友所有设备发给本机的未读消息，最多显示「99+」。

支持账号同步的 PaCore 会同步好友、私人备注、好友设备会话置顶、上次访问设备和删除。双方已批准的设备可收发新消息和文件。直连仍需双方对每对设备分别授权，好友不能远控。旧服务器会保留逐设备配对。外观、草稿和旧会话密钥保存在原设备。升级时保持开发团队和应用标识一致，先确认原会话可用。

0.2.4 增加了独立服务器身份、等待审批期间切换账号的检查和云盘配额更新。配额变为零时阻止新上传。回到前台后可手动恢复已预留的任务。

已在隔离 Linux 环境使用 Swift 6.2.3 和系统 libsodium 编译 Core 与 Tests，覆盖 crypto_box、XChaCha 独立向量、路由篡改、路径与符号链接、跨块目录、空文件、归档帧、设备授权与远控握手。使用独立的临时 PaCore 和回环地址进行跨语言测试。文件测试中的传输适配器通过测试管道访问回环分块 API，并模拟首次确认丢失。该结果不代表真机 WebRTC 链路验证。两份工程已用实际 XcodeGen 2.49.1 生成检查，Linux 下仅对生成器自身的 macOS 资源包查找做了适配。iOS 专属 Swift 文件仅进行了语法解析。

~~~sh
bash scripts/test-core.sh
bash scripts/test-core.sh /absolute/path/to/test-only-pacore
~~~

0.2.3 的回归在独立网络命名空间内运行。两次完整联测各通过 290 次回环 API 请求，另一次使用同一 PaCore 二进制验证旧接口子集，通过 29 次请求。请求次数会随信令轮询时序变化。实际速度需要在 iPhone 上另测。

`files-direct-v1` 联测用容量受限的内存通道代替 Apple WebRTC。Swift 两端走实际加密信令、PaCore 设备许可和逐块授权查询，使用临时账号、独立数据目录和回环服务。测试故意在首个归档请求中同步握手，以便可重复验证首块之后的路径。生产下载不会为了命中直传而增加等待。

- 同账号传输跨块目录，好友传输 8 MiB 加 135 字节的样本。正常路径校验首块归档和后两块直传，逐字节核对导出结果。
- 覆盖单方许可、已撤销但本地缓存仍显示允许、重复信令、错误消息绑定、撤回、强制断流、篡改密文并重算摘要、后台暂停、撤销与归档拒绝访问。
- 锁定版本的框架头和[数据通道实现](https://webrtc.googlesource.com/src/+/e4a7ca72d35873b589b3b5cb85bb016c60b2534d/sdk/objc/api/peerconnection/RTCDataChannel.mm)可用于核对可靠通道的重传限制字段。以上验证不覆盖 Apple SDK 类型检查、iPhone 与 Windows 或浏览器的实际 ICE 配对、速度、耗电和系统挂起行为。

上述脚本在 macOS 需要先执行 setup。Linux 可设置 PADESK_SODIUM 为解压后的 Clibsodium.xcframework 绝对路径，PADESK_LINUX_SODIUM 为宿主 libsodium.so 路径，PADESK_SQLITE_HEADER 和 PADESK_SQLITE_LIBRARY 分别指向 SQLite 头文件和动态库。测试创建随机临时数据与合成账号，不连接线上服务。禁止将生产服务入口作为测试参数。

联测新 PaCore 时，将 PADESK_ACCOUNT_LIBRARY 设置为宿主平台的账号静态库绝对路径。在 macOS 上可使用 `$PWD/account/lib/libpadesk_account_host.a`。该测试通过本地 PaCore 验证 OPAQUE 登录、设备撤销与重新批准、密码更改、账号恢复、历史补缺和滚动预留。历史直连测试使用内存通道模拟 WebRTC 传输，信令和授权经过本地服务。

如需验证服务升级，可额外将 PADESK_PREVIOUS_CORE 指向旧版 PaCore 的本地可执行文件。脚本在临时目录生成一个旧版合成账号，停止旧服务后用新核心重新打开同一临时库，验证原密码、设备身份和云盘密钥均可继续使用。

真机验收先完成两种 Target 的 SDK 编译和安装。再在隔离网络用测试用受信域名及证书配置测试环境。验证免费重签前后 Keychain 和共享容器、有限相册与拒绝授权、相册大视频、含空目录和跨块大文件、后台恢复、断网、配额用尽和清理、阅读定位、动态字体、VoiceOver、横竖屏和软键盘。附件直传应以测试账号分别验证同账号及好友双向发送、仅单方同意、直传中撤销、锁屏、断流和重新下载。核对导出文件哈希及归档回退，确认拒绝联系人直连时没有发送文件信令。远控应在两台本人明确授权的设备上验证拒绝、仅查看、批准控制、锁屏和主机快捷键停止、H.264 兼容及降级。不要以生产账号或真实隐私画面开展自动化测试。

## 依赖

- [swift-sodium 0.11.0](https://github.com/jedisct1/swift-sodium/releases/tag/0.11.0) 随附的 Clibsodium.xcframework，头文件标明 libsodium 1.0.22。静态链接，ISC，见 [许可](Resources/Licenses/libsodium.txt)。
- [WebRTC M159](https://github.com/stasel/WebRTC/releases/tag/159.0.0)，上游提交 e4a7ca72d35873b589b3b5cb85bb016c60b2534d。动态链接，BSD 三条款及附加专利授权，见 [许可](Resources/Licenses/WebRTC.txt)。
- 应用内「我的 → 关于」提供上述声明。XcodeGen 仅用于生成工程，不随应用分发。包版本、校验值和下载地址均固定在 [准备脚本](scripts/setup.sh) 中。

## 许可

Copyright © 2026 Passer1072. 本项目原创代码按 [GPL-3.0-only](LICENSE) 授权。第三方组件保留各自许可。
