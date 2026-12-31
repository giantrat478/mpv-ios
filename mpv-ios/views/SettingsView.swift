//
//  SettingsView.swift
//  mpv-ios
//
//  Created by Alex Kim on 27/2/2026.
//

import SwiftUI

struct SettingsView: View {
    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink(destination: PlaybackSettingsView()) {
                        Label("播放", systemImage: "slider.horizontal.3")
                    }
                    NavigationLink(destination: DecoderSettingsView()) {
                        Label("解码器", systemImage: "film.stack")
                    }
                    NavigationLink(destination: GesturesSettingsView()) {
                        Label("手势", systemImage: "hand.tap")
                    }
                    NavigationLink(destination: SubtitleSettingsView()) {
                        Label("字幕", systemImage: "captions.bubble")
                    }
                    NavigationLink(destination: AudioSettingsView()) {
                        Label("音频", systemImage: "waveform")
                    }
                    NavigationLink(destination: VideoSettingsView()) {
                        Label("画面", systemImage: "aspectratio")
                    }
                    NavigationLink(destination: HDRSettingsView()) {
                        Label("HDR", systemImage: "sun.max")
                    }
                } header: {
                    Text("播放器")
                } footer: {
                    Text("配置播放行为与硬件解码选项。")
                }

                Section {
                    NavigationLink(destination: NetworkSettingsView()) {
                        Label("网络", systemImage: "network")
                    }
                } header: {
                    Text("网络与连接")
                } footer: {
                    Text("HTTP 请求头、代理与流媒体缓冲选项。")
                }

                Section {
                    NavigationLink(destination: AboutView()) {
                        Label("关于", systemImage: "info.circle")
                    }
                } header: {
                    Text("信息")
                }

                Section(footer: Text("mpv-ios \(Bundle.main.appVersion) (\(Bundle.main.buildNumber))")) {}
            }
            .navigationTitle("设置")
        }
    }
}

struct GesturesSettingsView: View {
    @AppStorage("enableHoldSpeed") private var enableHoldSpeed: Bool = true
    @AppStorage("holdSpeedPlayer") private var holdSpeed: Double = 2.0
    @AppStorage("enableVerticalSwipe") private var enableVerticalSwipe: Bool = true
    @AppStorage("enableSwipeBrightness") private var enableSwipeBrightness: Bool = true
    @AppStorage("enableSwipeVolume") private var enableSwipeVolume: Bool = true
    @AppStorage("enableSwipeSeek") private var enableSwipeSeek: Bool = true
    @AppStorage("enablePinchZoom") private var enablePinchZoom: Bool = true

    var body: some View {
        List {
            Section {
                Toggle("双指缩放（铺满屏幕）", isOn: $enablePinchZoom)
            } header: {
                Text("缩放")
            } footer: {
                Text("双指捏合可在适应屏幕与铺满（裁剪）模式间切换。")
            }

            Section {
                Toggle("长按倍速", isOn: $enableHoldSpeed)
                HStack {
                    Text("长按倍速值")
                    Spacer()
                    Picker("", selection: $holdSpeed) {
                        Text("1.50×").tag(1.5)
                        Text("2.00×").tag(2.0)
                        Text("2.50×").tag(2.5)
                        Text("3.00×").tag(3.0)
                    }
                    .pickerStyle(.menu)
                }
            } header: {
                Text("长按手势")
            } footer: {
                Text("长按视频可临时切换播放速度，指示器会在几秒后自动隐藏。")
            }

            Section {
                Toggle("上下滑动调节亮度/音量", isOn: $enableVerticalSwipe)
                Toggle("左侧滑动调亮度", isOn: $enableSwipeBrightness)
                    .disabled(!enableVerticalSwipe)
                Toggle("右侧滑动调音量", isOn: $enableSwipeVolume)
                    .disabled(!enableVerticalSwipe)
            } header: {
                Text("上下滑动")
            } footer: {
                Text("开启后，在屏幕左半部分上下滑动调节亮度，右半部分调节系统音量；关闭总开关则同时禁用两者。")
            }

            Section {
                Toggle("左右滑动调节进度", isOn: $enableSwipeSeek)
            } header: {
                Text("左右滑动（横屏）")
            } footer: {
                Text("横屏时在画面上左右滑动调整进度：每 3pt 一个刻度对应整数 1 秒，跨刻度震动反馈并实时预览画面，松手精确跳转。")
            }
        }
        .navigationTitle("手势")
        .tint(Color("AccentColor"))
    }
}

// MARK: - Sub-pages

struct PlaybackSettingsView: View {
    @AppStorage("defaultSpeed") private var defaultSpeed: Double = 1.0
    @AppStorage("lockLandscape") private var lockLandscape: Bool = true
    @AppStorage("showFileTitle") private var showFileTitle: Bool = true
    @AppStorage("skipForwardSeconds") private var skipForward: Int = 10
    @AppStorage("skipBackwardSeconds") private var skipBackward: Int = 10
    @AppStorage("resumePlayback") private var resumePlayback: Bool = true
    @AppStorage("rememberSpeed") private var rememberSpeed: Bool = false
    @AppStorage("loopPlayback") private var loopPlayback: Bool = false
    @AppStorage("keepScreenOn") private var keepScreenOn: Bool = true
    @State private var showResumeCleared = false

    var body: some View {
        List {
            Section {
                HStack {
                    Text("默认倍速")
                    Spacer()
                    Picker("", selection: $defaultSpeed) {
                        Text("0.5×").tag(0.5)
                        Text("0.75×").tag(0.75)
                        Text("1×").tag(1.0)
                        Text("1.25×").tag(1.25)
                        Text("1.5×").tag(1.5)
                        Text("2×").tag(2.0)
                    }
                    .pickerStyle(.menu)
                }
                Toggle("锁定横屏", isOn: $lockLandscape)
                Toggle("显示文件名", isOn: $showFileTitle)
                Toggle("播放时屏幕常亮", isOn: $keepScreenOn)
            } header: {
                Text("通用")
            } footer: {
                Text("锁定横屏会让播放器保持横屏显示；竖屏播放时可用右下角旋转按钮切回横屏。")
            }

            Section {
                Toggle("继续上次播放进度", isOn: $resumePlayback)
                Toggle("记住上次播放倍速", isOn: $rememberSpeed)
                Toggle("循环播放当前视频", isOn: $loopPlayback)
                Button("清除全部播放进度记录") {
                    let ud = UserDefaults.standard
                    for key in ud.dictionaryRepresentation().keys where key.hasPrefix("resume_") {
                        ud.removeObject(forKey: key)
                    }
                    showResumeCleared = true
                }
                .foregroundStyle(.red)
            } header: {
                Text("播放行为")
            } footer: {
                Text("关闭「继续上次播放进度」后，每个视频都从头开始播放。")
            }

            Section {
                HStack {
                    Text("快进")
                    Spacer()
                    Picker("", selection: $skipForward) {
                        Text("5秒").tag(5)
                        Text("10秒").tag(10)
                        Text("15秒").tag(15)
                        Text("30秒").tag(30)
                    }
                    .pickerStyle(.menu)
                }
                HStack {
                    Text("快退")
                    Spacer()
                    Picker("", selection: $skipBackward) {
                        Text("5秒").tag(5)
                        Text("10秒").tag(10)
                        Text("15秒").tag(15)
                        Text("30秒").tag(30)
                    }
                    .pickerStyle(.menu)
                }
            } header: {
                Text("快进快退间隔")
            }
        }
        .navigationTitle("播放")
        .tint(Color("AccentColor"))
        .alert("已清除全部播放进度记录", isPresented: $showResumeCleared) {
            Button("好", role: .cancel) {}
        }
    }
}

struct DecoderSettingsView: View {
    @AppStorage("hardwareDecoding") private var hwDecoding: Bool = true
    @AppStorage("deinterlace") private var deinterlace: Bool = false

    var body: some View {
        List {
            Section {
                Toggle("硬件解码", isOn: $hwDecoding)
                Toggle("去隔行", isOn: $deinterlace)
            } header: {
                Text("视频")
            } footer: {
                Text("硬件解码将解码任务交给 GPU，若画面出现异常请关闭。")
            }
        }
        .navigationTitle("解码器")
        .tint(Color("AccentColor"))
    }
}

struct NetworkSettingsView: View {
    @AppStorage("networkUserAgent") private var userAgent: String = ""
    @AppStorage("networkCacheSize") private var cacheSize: Int = 150

    var body: some View {
        List {
            Section {
                HStack {
                    Text("User-Agent")
                    Spacer()
                    TextField("默认", text: $userAgent)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("HTTP")
            }

            Section {
                HStack {
                    Text("缓存大小")
                    Spacer()
                    Picker("", selection: $cacheSize) {
                        Text("50 MB").tag(50)
                        Text("150 MB").tag(150)
                        Text("300 MB").tag(300)
                        Text("500 MB").tag(500)
                    }
                    .pickerStyle(.menu)
                }
            } header: {
                Text("缓冲")
            } footer: {
                Text("更大的缓存可提升流媒体播放稳定性，但会占用更多内存。")
            }
        }
        .navigationTitle("网络")
    }
}

struct AboutView: View {
    var body: some View {
        List {
            Section {
                HStack {
                    Text("版本")
                    Spacer()
                    Text("\(Bundle.main.appVersion) (\(Bundle.main.buildNumber))")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("播放引擎")
                    Spacer()
                    Text("mpv")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("关于")
    }
}

// MARK: - Bundle helpers

private extension Bundle {
    var appVersion: String {
        infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }
    var buildNumber: String {
        infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }
}

#Preview {
    SettingsView()
}

// MARK: - Subtitle / Audio / Video settings (Chinese)

struct SubtitleSettingsView: View {
    @AppStorage("subtitleScale") private var subtitleScale: Double = 1.0
    @AppStorage("subtitlePosition") private var subtitlePosition: Int = 0
    @AppStorage("subtitleDelaySeconds") private var subtitleDelay: Double = 0.0

    var body: some View {
        List {
            Section {
                HStack {
                    Text("字幕大小")
                    Spacer()
                    Text(String(format: "%.1f×", subtitleScale))
                        .foregroundStyle(.secondary)
                    Stepper("", value: $subtitleScale, in: 0.5...2.5, step: 0.1)
                        .labelsHidden()
                }
                HStack {
                    Text("字幕位置")
                    Spacer()
                    Text("\(subtitlePosition)")
                        .foregroundStyle(.secondary)
                    Stepper("", value: $subtitlePosition, in: 0...100, step: 5)
                        .labelsHidden()
                }
            } header: {
                Text("显示")
            } footer: {
                Text("位置数值越大，字幕越靠上。")
            }

            Section {
                HStack {
                    Text("字幕延迟")
                    Spacer()
                    Text(String(format: "%.2fs", subtitleDelay))
                        .foregroundStyle(.secondary)
                    Stepper("", value: $subtitleDelay, in: -20...20, step: 0.25)
                        .labelsHidden()
                }
            } header: {
                Text("同步")
            } footer: {
                Text("正值让字幕延后出现，负值让字幕提前出现。")
            }
        }
        .navigationTitle("字幕")
        .tint(Color("AccentColor"))
    }
}

struct AudioSettingsView: View {
    @AppStorage("audioDelaySeconds") private var audioDelay: Double = 0.0

    var body: some View {
        List {
            Section {
                HStack {
                    Text("音频延迟")
                    Spacer()
                    Text(String(format: "%.2fs", audioDelay))
                        .foregroundStyle(.secondary)
                    Stepper("", value: $audioDelay, in: -10...10, step: 0.1)
                        .labelsHidden()
                }
            } header: {
                Text("同步")
            } footer: {
                Text("正值让声音延后，负值让声音提前，用于修正音画不同步。")
            }
        }
        .navigationTitle("音频")
        .tint(Color("AccentColor"))
    }
}

struct VideoSettingsView: View {
    @AppStorage("defaultFillVideo") private var defaultFillVideo: Bool = false

    var body: some View {
        List {
            Section {
                Toggle("默认铺满屏幕（裁剪）", isOn: $defaultFillVideo)
            } header: {
                Text("画面")
            } footer: {
                Text("开启后新打开的视频默认铺满屏幕并裁剪边缘；播放时仍可用双指捏合切换适应/铺满。")
            }
        }
        .navigationTitle("画面")
        .tint(Color("AccentColor"))
    }
}

// MARK: - HDR settings (Chinese)

struct HDRSettingsView: View {
    @AppStorage("hdrDynamicRange") private var hdrDynamicRange: String = "automatic"

    var body: some View {
        List {
            Section {
                Picker("HDR 显示模式", selection: $hdrDynamicRange) {
                    Text("自动（推荐）").tag("automatic")
                    Text("高动态范围").tag("high")
                    Text("受限 HDR").tag("constrainedHigh")
                    Text("标准 SDR").tag("standard")
                }
            } header: {
                Text("高动态范围")
            } footer: {
                Text("自动：由系统根据屏幕与内容决定显示方式，通常效果最好。\n高动态范围：尽量使用屏幕的全部 HDR 亮度，高光更亮。\n受限 HDR：保留 HDR，但限制亮度，避免刺眼或与其他界面不协调。\n标准 SDR：把 HDR 内容压缩到 SDR 亮度显示，最省电，但高光层次会减少。\n\nHDR 视频需要开启「硬件解码」（设置 → 解码器）才能保留 HDR 信息。")
            }
        }
        .navigationTitle("HDR")
        .tint(Color("AccentColor"))
    }
}
