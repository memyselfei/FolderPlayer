# FolderPlayer（iPad mini 7 本地播放器）

SwiftUI 界面，双播放内核：苹果原生 AVPlayer（支持画中画）+ MobileVLCKit（全格式）。iOS / iPadOS 18.0+，适配 iPad mini 7。

## 功能
- 媒体文件夹支持一次多选添加多个（文件选择器里可多选），随时继续添加或长按移除；顶部「全部文件夹」汇总所有文件夹，按各自的文件夹层级分类浏览
- 自建分类：多选文件加入 / 新建分类 / 从分类移除
- 全格式：AVPlayer 支持的走原生内核（mp4 / mov / m4v / mp3 / m4a / aac / wav / flac 等）；其余格式（mkv / avi / flv / wmv / webm / ts / m2ts / mpg / rmvb / ogg / opus / wma 等）自动走 VLC 内核，AVPlayer 播不了的文件也会自动回退到 VLC
- 播放：自研控制层，进度条、±10 秒、倍速（0.5×–2×）、自动播下一集、后台音频、记忆进度、最近播放
- 手势：
  - 长按屏幕：2× 倍速，松开恢复
  - 左半屏上下滑：亮度；右半屏上下滑：音量
  - 水平滑动：拖动进度
  - 双击左/右：快退/快进 10 秒，双击中间：播放/暂停
  - 单击：显示/隐藏控制条
- 字幕傻瓜式：无外挂字幕的视频打开后自动判断语音语言（日 / 英 / 中）→ 自动识别字幕 → 自动翻译成中文并显示；VLC 格式（mkv/avi/ts 等）用 VLC 转码提取音轨再识别；设置里可关
- 字幕：同目录同名 .srt / .vtt 自动匹配；自动识别（Speech，中文 / 英语 / 日语）；自动把英语 / 日语字幕翻译成中文（Translation），也可手动译成中文 / 英语 / 日语
- 苹果特性：画中画（AVPlayer 内核）、AirPlay、键盘快捷键、后台音频、多窗口 / 分屏、触觉反馈
- 夜间模式：外观 跟随系统 / 浅色 / 深色 + 暖色护眼滤镜（强度可调），播放页月亮按钮快速开关

## 没有 Mac：GitHub Actions 出未签名 IPA
1. 新建 GitHub 仓库，把本目录全部内容推上去（含 `.github/workflows/build-ipa.yml`）
2. 仓库 Actions → Build unsigned IPA → Run workflow（默认 macos-26 runner，可传 macos-15-intel）
3. 跑完下载 artifact `FolderPlayer-unsigned-ipa`，解压得到 `FolderPlayer-unsigned.ipa`
4. 用 Sideloadly 等工具自签装到 iPad mini 7

## 有 Mac
1. `pod install`
2. 打开 `FolderPlayer.xcworkspace`，Signing & Capabilities 选自己的 Team / 改 Bundle ID
3. 连 iPad mini 7 运行
