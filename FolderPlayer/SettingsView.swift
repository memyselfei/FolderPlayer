import SwiftUI

struct SettingsView: View {
    @AppStorage("appearanceMode") private var appearanceMode = "system"
    @AppStorage("nightShiftEnabled") private var nightShiftEnabled = false
    @AppStorage("nightShiftIntensity") private var nightShiftIntensity = 0.5
    @AppStorage("autoSpeechEnabled") private var autoSpeechEnabled = true

    var body: some View {
        Form {
            Section("外观") {
                Picker("外观模式", selection: $appearanceMode) {
                    Text("跟随系统").tag("system")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                }
                .pickerStyle(.segmented)
            }

            Section("夜间护眼") {
                Toggle("夜间模式（暖色滤镜）", isOn: $nightShiftEnabled)
                if nightShiftEnabled {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            Image(systemName: "moon.fill")
                                .foregroundStyle(.orange)
                            Slider(value: $nightShiftIntensity, in: 0.1...1.0)
                        }
                        Text("强度 \(Int(nightShiftIntensity * 100))%")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("夜间模式会给整个屏幕加一层暖色滤镜，减少蓝光；外观里的深色模式则让界面和系统控件跟随系统深色。播放页右上角月亮按钮也能快速开关。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("播放与字幕") {
                Toggle("无字幕视频自动识别并翻译成中文", isOn: $autoSpeechEnabled)
                Text("• 长按画面：2× 加速，松开恢复\n• 左半屏上下滑：亮度\n• 右半屏上下滑：音量\n• 水平滑动：拖动进度\n• 双击左/右：快退/快进 10 秒；双击中间：播放/暂停\n• 单击：显示/隐藏控制条")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("识别引擎：内置本地 Whisper（large-v3-turbo 量化版），不依赖苹果语音识别权限和听写资源，离线也能识别。打开没有字幕的英/日/中原版视频时，会自动判断语言、识别出带时间轴字幕并翻译成中文；已有外挂字幕的英语、日语视频会自动翻译成中文。字幕菜单里也能手动指定语言。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("关于") {
                LabeledContent("版本", value: "2.4")
                LabeledContent("最低系统", value: "iOS / iPadOS 18.0")
            }
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
    }
}