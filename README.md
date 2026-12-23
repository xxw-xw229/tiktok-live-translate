# 直播翻译（小谢自己的 TikTok 直播翻译软件）

这是我们自己做的 iOS 软件，不是现成软件。

**验收标准**：打开这个软件开始后，切到 TikTok 进直播间，
中文字幕小窗飘在 TikTok 画面上，主播说外语，窗里出中文。
做不到这条，不算完成。

## 怎么实现（技术路线）

1. **Broadcast Upload Extension（扩展）**：点系统共享按钮确认后，
   扩展抓到全手机的系统声音，包括 TikTok 直播的声音，戴耳机也行。
   扩展只做一件事：把声音转成 16kHz 单声道，写进共享环形缓冲。
   因为扩展内存上限约 50MB，识别和翻译放扩展里会被系统杀掉，
   所以扩展不做重活。画面和麦克风声音直接丢弃，不录小谢自己的声音。
2. **主 App**：从共享缓冲读声音，用苹果 Speech 本机识别成原文，
   用苹果 Translation 框架（iOS 26）翻成简体中文。
3. **画中画字幕窗**：`AVPictureInPictureController` +
   `AVSampleBufferDisplayLayer`，把字幕实时画成帧喂进去。
   切到 TikTok 时自动进画中画，飘在 TikTok 画面上，能拖动缩放。
   主 App 靠画中画 + audio 后台模式保持运行，字幕不断。

主 App 和扩展靠 **App Group**（`group.com.xiaoxie.tiktoklivetranslate`）
共享容器传音频和状态。

## 用法（装好以后）

1. 打开「直播翻译」，选主播语言（英文/日文/韩文/西班牙文/泰文/越南文/法文/德文）。
2. 点「开始翻译」，允许语音识别权限；第一次会下载语言包，等它下完。
3. 点系统共享按钮，弹窗里选「直播翻译」，点「开始直播」。
   这是 iOS 规定动作，每次开始都要确认一次，绕不过去。
4. 切到 TikTok 进直播间，字幕窗飘在画面上出中文，能拖到不挡主播的位置。
5. 不用了：点字幕窗关闭，或回软件点「停止」，并在状态栏停止屏幕共享。

红色状态栏/灵动岛提示是系统在共享屏幕，正常现象。
字幕会比主播说话晚几秒（识别+翻译的时间），这是这类软件的通病。

## 现状：还差什么才能装到小谢手机（实话）

**现在装不了。** 源码写完了，但小谢没有 Mac、没有 Apple Developer 账号，
iOS 软件必须签名才能装到 iPhone 上。两条路：

### 路一：免费签名（不用付费账号，但要一台电脑）

- 需要一台 Mac（或借一台）装 Xcode 26，用免费 Apple ID 登录，
  把工程打开，两个 target 都选自己的 Personal Team，改掉 bundle id
  和 App Group 为自己名下的唯一名字，连上 iPhone 点运行即可装。
- 免费签名的限制：**装上只能用 7 天**，过期打不开，要重新连电脑装一次；
  最多同时装 3 个自签软件；部分能力受限，
  App Group 和 Broadcast 扩展在免费 Personal Team 下能否顺利开通
  **没有真机验证过**，有可能卡在签名这一步。
- 没有 Mac 的替代：Windows 上用 AltStore/SideStore 侧载需要先有
  编译好的 .ipa，而编译 .ipa 仍然需要 Mac/Xcode，这条绕不过去。
  云 Mac 租用（按小时付费）可以完成编译+签名，但属于付费且未验证。

### 路二：付费 Apple Developer 账号（每年 99 美元）

- 仍然需要 Mac + Xcode 编译（或云 Mac / GitHub Actions macOS 构建机）。
- 好处：签名有效期 1 年，App Group、扩展等能力完整开通，
  还能用 TestFlight 发到自己手机，不用连线。
- 账号注册要实名和付款，小谢目前没有信用卡，这条暂时走不通。

### 路三：免费云 Mac 编译（不用自己有 Mac，但装机仍要签名）

工程里已备好两套免费云编译配置，云端有现成的苹果电脑帮我们编译：

- `.github/workflows/ios-build.yml`：GitHub Actions 的 macOS 构建机
  （macos-26，带 Xcode 26）。把整个工程推到 GitHub 仓库，
  在 Actions 页手动点 Run workflow，跑完下载
  `TikTokLiveTranslate-unsigned-ipa` 这个 artifact。
  公开仓库的 macOS 构建分钟免费；私有仓库有每月免费额度，
  macOS 分钟按倍数扣，以 GitHub 官方计费页为准。
- `codemagic.yaml`（备选）：Codemagic 免费档有每月构建分钟数，
  连接 Git 仓库后选 `ios-unsigned` 工作流手动构建，下载同名 ipa。

**必须说清的三件事：**

1. 免费云 Mac 只能解决「编译」：验证代码在真 Xcode 26 里能不能编过，
   并打包出一个 ipa 文件。**这个包是未签名的，不能直接装到 iPhone**，
   点它不会安装，这是苹果的规矩，绕不过去。
2. 装机仍需签名，二选一：
   - 免费 Apple ID 个人签名：装上只能用 **7 天**，过期重装；
     且 App Group + Broadcast 扩展在免费团队下能否开通未真机验证。
     常见做法是把未签名 ipa 交给 AltStore/SideStore 这类侧载工具，
     用自己的 Apple ID 在电脑上签名后装机（仍需一台电脑配合，
     且扩展/App Group 是否放行要真机试了才知道）。
   - 付费 Apple Developer 账号（99 美元/年）：签名 1 年、
     能力完整开通、可用 TestFlight。小谢没信用卡，暂时走不通。
3. 真跑云编译需要先有账号：GitHub 账号或 Codemagic 账号，
   注册要本人邮箱验证，这一步必须小谢本人完成，
   注册好把仓库建好，后面的编译我们来跑、只报结果。

### 结论

代码层面验收路线是通的（系统声音抓取 + 本机识别翻译 + 画中画飘窗
都是 iOS 26 官方能力，现成同类软件就是这么做的）。
编译这一步可以用免费云 Mac 解决（见路三），
**剩下的真正卡点是签名装机**：未签名包不能直接装，
免费签名只有 7 天且扩展能力未验证，付费账号暂时办不了。
下一步：小谢本人注册 GitHub（或 Codemagic）账号后，
我们先在云端真编译一遍确认代码能编过，再走签名装机真机验收；
或借一台 Mac 用免费签名先装上试（7 天一续）。

## 还没验证的（装上后要真机测）

- 免费 Personal Team 下 App Group + Broadcast 扩展签名是否放行。
- 主 App 切到 TikTok 后是否被系统挂起（画中画+audio 后台模式理论上保活，
  未真机验证）。
- Speech 本机识别在直播吵闹环境下的准确率和延迟。
- Translation 语言包下载后离线翻译是否稳定。
- 长时间（30 分钟以上）运行扩展/主 App 是否被系统杀掉。

## 工程结构

```
TikTokLiveTranslate.xcodeproj/   Xcode 工程（主 App + 扩展两个 target）
TikTokLiveTranslate/             主 App：界面、识别翻译发动机、画中画字幕窗
BroadcastExtension/              扩展：抓系统声音转发（只做这一件事）
Shared/                          两边共用：配置、跨进程音频环形缓冲
.github/workflows/ios-build.yml  免费云编译（GitHub Actions macOS，不签名打包）
codemagic.yaml                   备选免费云编译（Codemagic，不签名打包）
```

系统要求：iOS 26 以上（Translation 无界面会话和画中画自动启动都要新系统）。
