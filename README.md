<div align="center">
  <img src="docs/icon.png" width="136" height="136" alt="Macmony 图标 / Macmony icon">
  <h1>Macmony</h1>
  <p>想在 Mac 上跑鸿蒙，就动手试了试。<br>I wanted to run HarmonyOS on a Mac, so I gave it a try.</p>
  <p>
    <a href="https://github.com/Eason206/Macmony/releases/tag/v0.7.4"><strong>下载 v0.7.4 · Download v0.7.4</strong></a> ·
    <a href="docs/DEVELOPMENT.md">自己编译 · Build from source</a> ·
    <a href="https://github.com/Eason206/Macmony/issues">提个 Issue · Report an issue</a>
  </p>
  <p><a href="#中文">中文</a> · <a href="#english">English</a></p>
</div>

---

## 中文

最开始是看到 [Droidmony](https://github.com/NarYuki/Droidmony) 能在安卓手机里跑鸿蒙。我就想，Mac 也是 ARM 啊，能不能也试一下？

后来发现，CPU 这关过了，显卡还在后面等着我。

第一次在 Mac 上看到 HarmonyOS 的开机动画，我以为这事差不多了。结果它就一直停在那儿。

后来终于看到了橙色的小箭头。点一下，出来的是华为的「选择语言」。这个瞬间还挺开心的。

> [!IMPORTANT]
> 当前为 v0.7.4。这个版本修复了鸿蒙电脑虚拟机中同时出现两个鼠标指针的问题：使用虚拟机鼠标时只保留 HarmonyOS 自己的指针，隐藏 Mac 指针，移出窗口或切回本地操作时恢复 Mac 指针。界面对应 v0.7.2 加入的多语言支持：简体中文、繁體中文、English、日本語、한국어、Қазақша、Русский、Türkçe、Français、Кыргызча、Oʻzbekcha，其他语言回退英文。之前发的 v0.5.0 只能看系统恢复的第一帧。手机端已修复首次设置和激活跳过等问题；这个分支加入了实验性的 GPU 加速：HarmonyOS 的 Vulkan 经 MoltenVK 交给 Mac 的 GPU 执行，画面最高 120 Hz，默认开启，可在齿轮菜单关闭，不可用时自动改用软件渲染。它已在独立的测试虚拟机里验证，还没有配合完整固件测试。MateBook Pro 仍是实验性的，可能无法显示。应用没有 Apple 公证。

### 怎么跑

准备一台 Apple Silicon Mac，系统版本至少 macOS 13。GPU 加速所需的 QEMU 已包含在应用里；软件渲染也使用它。内置版本无法运行时改用 Homebrew 的 QEMU（`brew install qemu`）。可以直接下载 [Releases](https://github.com/Eason206/Macmony/releases) 里的 `Macmony-arm64.zip`，或按[这里](docs/DEVELOPMENT.md#构建和验证)自己编译。应用还没有 Apple 公证。

1. 打开 Macmony，左边选设备，点「下载并安装」。有匹配的华为完整更新包也可以直接选本地 ZIP。
2. 等它从华为下载固件。能暂停、续传，切换设备也不影响进度。第一次开机还会从 iDroidmony 的 GitHub 发布页取大约 81 MB 的运行组件。
3. 看到欢迎页，点下面的橙色按钮。默认离线，虚拟机要联网的话先在齿轮里打开，再重新启动。

### 目前试了这两台

| 设备 | HarmonyOS | 下载大小 | 实测进度 |
| --- | --- | ---: | --- |
| Pura 70 Pro+ · HBN-AL10 | 7.0.0.107 | 7.05 GB | 首次设置、激活跳过、进入桌面（软件渲染较慢） |
| MateBook Pro · HAD-W24 | 7.0.0.105 | 11.96 GB | 完整系统实验性启动，部分情况可能无法显示 |

手机记得留至少 19 GB，电脑留 34 GB。原来的「恢复工具」还在，只想试 Shell 的话不用下完整包。要进正常系统，点上面的「启动 HarmonyOS」。

### 操作

手机旁边有音量、电源、Home、后台、上一页和设置。Home 模拟从屏幕下方向上滑，后台会多停一下。首次设置期间部分手势可能被系统拦住。银色边框可以在左下角关掉。

电脑里点击画面就能把键盘焦点交给虚拟机，右上角可以切换全屏。声音从 Mac 播放，鸿蒙和 Mac 的音量保持一致。鸿蒙应用录音时会使用 Mac 的麦克风，第一次使用时 macOS 会请求权限。

电脑里可以直接用 Mac 的快捷键：Command+C、V、X、A、Z、S、F 等，Command 或 Option 加方向键移动光标。单按一下 Command 打开鸿蒙的启动器，Control+Command 加按键对应鸿蒙自己的系统快捷键。在 Mac 上复制的文字，按 Command+V 就能粘贴到鸿蒙里（最多 1 MB，只有文字）。Command+Q、Command+H 等仍由 Mac 处理。

如果卡住了，可以到「设备文件」里找对应设备的 `harmony.log`，带上 Mac 芯片、系统版本和最后几行日志去 [Issues](https://github.com/Eason206/Macmony/issues) 找我。记得先遮掉个人信息。

### 谢谢

[Droidmony](https://github.com/NarYuki/Droidmony) 让我有了这个想法，恢复 Shell 也用到了它的运行时。[HarmonyMac](https://github.com/0x535a/HarmonyMac) 给了我用 Linux 内核启动鸿蒙用户态的思路。手机真正亮起来还得感谢 [iDroidmony](https://github.com/ZONGRUICHD-Rd/iDroidmony)，这里使用了它的 Linux 客体、软件渲染和驱动组件。Mac 上的启动器、设备管理和输入显示由 Macmony 实现。其他依赖和修改记录见[第三方说明](notices/README.md)。

这是个人实验项目，和华为没有隶属关系。请只使用你有权使用的固件。

---

## English

It started when I saw [Droidmony](https://github.com/NarYuki/Droidmony) running HarmonyOS inside an Android phone. I thought: a Mac is ARM too, so why not try it here?

Then I found out that getting past the CPU was only the beginning — the GPU was still waiting for me.

The first time I saw the HarmonyOS boot animation on my Mac, I thought I was almost done. Then it just sat there.

Eventually I saw the little orange arrow. I clicked it, and Huawei's "Choose your language" screen appeared. That moment made me pretty happy.

> [!IMPORTANT]
> Current version: v0.7.4. This release fixes the two mouse pointers appearing at once in the HarmonyOS PC virtual machine: while the virtual machine mouse is active, only HarmonyOS’s own pointer is shown and the Mac pointer is hidden; moving out of the window or returning to local interaction restores the Mac pointer. The interface includes the languages added in v0.7.2: Simplified Chinese, Traditional Chinese, English, Japanese, Korean, Қазақша, Русский, Türkçe, Français, Кыргызча, and Oʻzbekcha; other languages fall back to English. The earlier v0.5.0 release could only show the first frame of the system recovery UI. The phone build now gets through first-time setup and skips activation problems; This branch adds experimental GPU acceleration: HarmonyOS's Vulkan runs on the Mac's GPU through MoltenVK, with the display at up to 120 Hz. It is on by default, can be turned off in the gear menu, and falls back to software rendering when unavailable. It has been verified in a separate test virtual machine, not yet with the full firmware. MateBook Pro remains experimental and may not display correctly. The app is not notarized by Apple.

### How to run

You need an Apple Silicon Mac running macOS 13 or later. The QEMU needed for GPU acceleration is included in the app. Software rendering uses it too. If it cannot run on your Mac, Homebrew's QEMU (`brew install qemu`) is used instead. Download `Macmony-arm64.zip` from [Releases](https://github.com/Eason206/Macmony/releases), or follow [these instructions](docs/DEVELOPMENT.md) to build it yourself. The app is not notarized by Apple.

1. Open Macmony, pick a device on the left, and click "Download and Install" (下载并安装). If you already have a matching full Huawei update package, you can choose the local ZIP instead.
2. Let it download the firmware from Huawei. Downloads can be paused and resumed, and switching devices does not interrupt them. The first boot also downloads about 81 MB of runtime components from iDroidmony's GitHub releases.
3. When the welcome screen appears, click the orange button below it. The VM is offline by default; to let it connect to the internet, turn networking on in the gear menu and restart it.

### The two devices tested so far

| Device | HarmonyOS | Download size | What works so far |
| --- | --- | ---: | --- |
| Pura 70 Pro+ · HBN-AL10 | 7.0.0.107 | 7.05 GB | First-time setup, activation skip, home screen (slow with software rendering) |
| MateBook Pro · HAD-W24 | 7.0.0.105 | 11.96 GB | Full system boots experimentally; may not display correctly in some cases |

Keep at least 19 GB free for the phone and 34 GB for the PC. The old "Recovery Tool" is still there, so you do not need the full package if you only want to try the shell. To boot the normal system, click "Start HarmonyOS" (启动 HarmonyOS).

### Controls

Next to the phone screen are volume, power, Home, recent apps, back, and settings buttons. Home simulates a swipe up from the bottom of the screen, and recent apps pauses a little longer. Some gestures may be intercepted by the system during first-time setup. You can hide the silver bezel from the bottom-left corner.

On the PC image, click the screen to give keyboard focus to the VM; use the top-right corner to toggle full screen. Sound plays on the Mac, and its volume and HarmonyOS's stay the same. HarmonyOS apps that record use the microphone of the Mac, and macOS asks for permission the first time.

Mac shortcuts work on the PC: Command+C, V, X, A, Z, S, F and so on, and Command or Option with the arrow keys to move the cursor. Tap Command alone for HarmonyOS's launcher, and hold Control+Command for its own system shortcuts. Text copied on the Mac can be pasted in HarmonyOS with Command+V (up to 1 MB, text only). Command+Q, Command+H and a few others still belong to the Mac.

To install a HarmonyOS app, click "Install .hap…" below the screen or choose it in the File menu, and pick a `.hap`, `.hsp` or `.app` file. Unsigned packages are signed on your Mac with a key of its own. Signed ones keep their signature, and HarmonyOS decides whether it trusts it. The app has to support the device: `2in1` for the PC, `phone` for the phone.

If the VM gets stuck, open "Device Files" (设备文件) and find that device's `harmony.log`. Report it on [Issues](https://github.com/Eason206/Macmony/issues) with your Mac chip, macOS version, and the last few log lines. Please redact your personal information first.

### Thanks

[Droidmony](https://github.com/NarYuki/Droidmony) gave me the initial idea, and its runtime is also used for the recovery shell. [HarmonyMac](https://github.com/0x535a/HarmonyMac) showed me how to boot the HarmonyOS user space with a Linux kernel. Getting the phone to actually light up would not have happened without [iDroidmony](https://github.com/ZONGRUICHD-Rd/iDroidmony); Macmony uses its Linux guest, software rendering, and driver components. The Mac launcher, device management, and input and display layers are implemented by Macmony. See [third-party notices](notices/README.md) for other dependencies and modifications.

This is a personal experiment and is not affiliated with Huawei. Please only use firmware you have the right to use.
