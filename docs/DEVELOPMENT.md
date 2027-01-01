# Macmony

Apple Silicon 上的 HarmonyOS 启动实验。macOS 启动器使用 SwiftUI，系统启动实验通过 QEMU 和 Hypervisor.framework 运行 Linux ARM64 内核。恢复 Shell 使用独立的 Unicorn 用户态运行时。

## 使用华为固件

应用面向 macOS 13 以上的 Apple Silicon Mac。安装 Homebrew 的 QEMU 后，在侧栏选设备，点「下载并安装」。有完整固件的可以在更多菜单选择本地 ZIP。只接受指定机型和版本。预留至少 19 GB（手机）或 34 GB（电脑）空间，应用数据增多后需要更多空间。

- 运行目录在 `~/Library/Application Support/Macmony`。每台设备单独保留下载和分区。应用通过 HTTPS 从华为下载更新包，支持断点续传。提取时核对分区表内的 SHA-256，不验证发行者签名。请只使用已获授权且来源可信的固件。
- 首次启动从 [iDroidmony v0.1.1 发布页](https://github.com/ZONGRUICHD-Rd/iDroidmony/releases/tag/v0.1.1) 获取约 81 MB 的包。校验包哈希后只提取 kernel、guest.erofs 和 data.sparse。每次启动重新核对三个文件的哈希。Macmony 不运行上游 iOS 应用。内核和固件均不在分发包里。
- `harmony_guest.py` 调用 QEMU 和 Hypervisor.framework。system、vendor、chip_prod、sys_prod、cust 和驱动盘只读，用户数据写入每台设备自己的 `compat-data.img`。它是标称 64 GiB 的稀疏文件，实际占用随写入增长。旧实验的 userdata.img 会保留。虚拟机默认离线，设置中可为具体设备开启用户态 NAT，重启后生效。没有共享 Mac 目录或转发入站端口。
- 每次开机从 App 的客体启动程序创建临时 initramfs。上游软件渲染器和 virtio-gpu 负责图形，App 经共享内存接收实际画面，恢复模式和 Homebrew 的 QEMU 使用本地 RFB 客户端。手机默认双核，流畅模式为 480×1080，关闭后为 720×1620。电脑 1440×960，默认四核。输入和关机经私有 virtio 串口发送。电脑在画面取得焦点时转发键盘，失焦会松开按键。鼠标模拟单指触摸。音频输出尚未接入。
- 首次启动时请等安装系统应用完成。日志在 `devices/phone/harmony.log` 或 `devices/pc/harmony.log`。启动标志、运行事件和首次设置是不同的检查点。测试需确认实际能点击切换页面。账号、条款和激活由用户自己处理。
- 「恢复工具」是单独的调试入口。「在线准备」只提取恢复环境。「打开 Shell」每次执行一条命令，例如 `echo $((6*7))`。「启动系统恢复」才需要另备 dtc 和 `kernel/Image`，使用 recovery.log。

## 构建和验证

需要 Git、Xcode（推荐 26 以上以编译 Icon Composer 资源）、Python 3.11、Homebrew 的 llvm、lld 和 Android NDK。设置 ANDROID_NDK_HOME 指向 NDK 根目录。NDK 提供 DRM 头文件和恢复环境的交叉编译工具。vm/guest/deps.py 在 build 目录按固定提交取得 iDroidmony 客体源码，校验 Alpine 的编译依赖，使用 Clang 生成静态 ARM64 启动程序。vm/guest/build-host.sh 和 desktop.inc 记录显示密度、PC 驱动映射等改动；保留上游在 `gen` 覆盖层写入 `sys_prod/etc/oobe/oobe_page.json` 的逻辑，按与 Droidmony 相同的页面键删除激活锁和恢复密钥页面，但不启用上游对 AppKit 的二进制改动。无需在目标机安装 Android 模拟器。若 Xcode 不支持 .icon，则使用相同设计预编译的 icns。

```sh
make test
make app
open build/Macmony.app
```

分发包位于 `build/Macmony-arm64.zip`。本地使用临时签名，未做 Developer ID 签名或 Apple 公证。GitHub Actions 尝试构建开发包，不会自动发布 Release。发布前请检查所有依赖的许可、对应源码及分发条件。

### GPU 加速

客体里的 Mesa Venus 驱动把 Vulkan 命令经 virtio-gpu 送到 QEMU 进程内的 virglrenderer，再由 MoltenVK 转成 Metal。画面合成仍走原来的二维通道，由客体的 CPU 完成。

- `vm/gpu/build.sh` 构建 `build/gpu`，约一分钟，源码未变时跳过。先执行 `brew install meson ninja pkgconf glib pixman libslirp dtc molten-vk vulkan-headers libepoxy`。QEMU 11.2.0 核对 SHA-256，utmapp/virglrenderer 固定提交。
- `qemu.patch` 新增 `virtio-gpu-venus-pci` 设备。QEMU 自带的 Venus 需要 OpenGL 显示后端，macOS 上没有，这个设备不需要。
- `virglrenderer.patch` 让客体分配的共享图片可以直接作为 Vulkan 内存使用，修正鸿蒙着色器中值为 0 的 ArrayStride，并优先加载应用内的 MoltenVK。
- `probe.c` 在每次启动前检查 GPU，输出线性图片的行对齐，经 `drmy.rows` 传给客体。客体据此安装 `venus.so`。检查失败或 QEMU 无法启动时改用软件渲染，原因写在应用日志中。
- 内核参数 `tlb_keeps` 必须保留。客体内核默认假设切换 ASID 会清空 TLB，这只适用于 QEMU 的软件 CPU，不适用于 HVF。
- 打包的动态库来自构建机的 Homebrew，最低系统版本与构建机一致。更旧的 macOS 会自动改用软件渲染。发布请在希望支持的最低系统上构建。
- `MACMONY_GPU=0` 可在命令行关闭加速。

### 电脑黑屏的原因

兼容层的 Binder 会先发完一条消息里的所有文件句柄，接收方才能开始读取，而 Linux 默认每个数据报 socket 只排队 10 个。电脑桌面图层多，一次回复的 fence 超过 10 个时双方互相等待，画面一直是黑的。启动参数 `sysctl.net.unix.max_dgram_qlen=2400` 解决这个问题，软件渲染也需要它。`tlb_keeps` 告诉客体内核 TLB 不会在切换 ASID 时清空，HVF 下两种渲染方式都要设置。

### 电脑首次设置停在「正在激活」

联网页之后，向导会打开 `activation_lock` 页面等待华为服务器，虚拟机无法完成。上游只在固件自带 `sys_prod/etc/oobe` 目录时才写入跳过这些页面的 `oobe_page.json`，而 HAD-W24 没有这个目录。`vm/guest/build-host.sh` 把条件改为 `sys_prod/etc`，电脑和手机使用同一份页面列表。

### 图标空白的原因

华为的绘图引擎在同一个渲染通道里，一边写入颜色附件，一边用 subpass input 读取它来计算路径。MoltenVK 1.4.2 把这种读取转换成普通纹理，读到的是旧内容，图标因此空白。`virglrenderer.patch` 在创建管线时标记这些着色器，`metal_reads.cpp` 链接在 MoltenVK 的着色器转换函数之前，只为它们启用 Metal 的 framebuffer fetch。

`metal_reads.cpp` 依赖 MoltenVK 1.4.2 的内部结构偏移。使用其他版本时，`build.sh` 会给出警告并使用未修改的库，图标会再次空白。升级 MoltenVK 时必须重新核对这些偏移。

### 浏览器缓慢、花屏的原因

浏览器的图形进程会反复崩溃重启，有两个原因。一是它的着色器把纹理命名为 `sampler`，SPIRV-Cross 保留了这个名字，与 Metal 的类型重名，编译失败后整个设备丢失。`metal_reads.cpp` 在转换前给这类名字换成大写开头。二是 iDroidmony 的 Vulkan 驱动交出画面时，信号量总是取自进程打开的第一个设备，而浏览器会打开两个。`vm/guest/front.c` 是放在它前面的一层驱动（`vulkan.mac.so`），为每个设备准备各自的信号量，其余调用原样转发。它编译后嵌入客体启动程序，由 `desktop.inc` 写入并登记到 ICD 列表。

网页整页变白是第三个原因。客体的私有内存类型在 Mac 上没有宿主指针，MoltenVK 拒绝导入（`Imported memory must be host-visible`），之后绑定图片出错，整条命令环失效，图形进程退出。`virglrenderer.patch` 在导入共享内存时，如果客体选的类型不可导入，就改用第一个可导入的类型。

### 滚动卡顿的原因

华为的显示驱动把锁和元数据表放在每张图片的末尾，按偏移映射。iDroidmony 的内核补丁允许部分映射，却忽略偏移，总是从第一个字节映射，于是合成器把第一个像素当成锁，每次查询最多调用十万次 `sched_yield`，滚动时占满一个 CPU，屏幕只有约 69 fps，第一个像素还会被清零。`vm/guest/tune-kernel.sh` 让 `virtgpu_vram.c` 按请求的偏移映射。

触控板滑动由 `vm/guest/pointer.py` 换成虚拟触控板上的两根手指。手指位置不再限制在触控板范围内，否则一次长滑动会在边缘停住，松手后也没有惯性。单帧位移过大时会被 libinput 丢弃，多出的部分留到下一帧。

### 着色器管线缓存

每个客体程序有自己的缓存文件（`vk_pipeline_cache.bin.<程序名>`，最大 32 MB），由低优先级线程读取和保存，不占用绘图线程。以前所有程序共用一个文件，Metal 自己的缓存为空时，读取 19 MB 要 38 秒，期间桌面不动。旧的 `vk_pipeline_cache.bin` 不再使用，可以删除。

### 电量

worker 用 `pmset -g batt` 读取 Mac 的电量和充电状态，启动时写入 `drmy.battery` 和 `drmy.charging`，之后每 5 秒检查一次，变化时发送 `B 电量 状态`。没有电池的 Mac 显示为 100%、已充满。

### 屏幕亮度

鸿蒙的亮度滑块和 Mac 的屏幕亮度双向同步。显示驱动收到 `SetDisplayBacklight` 后经 `D_LIGHT` 通知 `screen.cc`，worker 输出 `@guest light 1-255`，App 用 DisplayServices（亮度键背后的私有接口）调整 Mac。反方向由 App 发送 `light N`，客体内的 `macmony_light`（`light.c`）调用鸿蒙自己的 `libdisplaymgr`。滑块位置 p 与数值的关系是 255 × p^1.78，所以两边滑块位置一致。

启动时以 Mac 的亮度为准。Macmony 不在前台、鸿蒙息屏或外接显示器不支持调光时不改动 Mac 的亮度。逻辑在 `App/Brightness.swift`。

### 颜色

鸿蒙输出的是面板原始数值，不带颜色配置。`MetalScreenView` 把画面标记为当前显示器的颜色配置（系统设置中选择的那个），换屏幕或更换配置时更新。以前固定标记为 sRGB，在 P3 屏幕上显得发灰。

### 声音和麦克风

华为对扬声器的声音做了针对笔记本喇叭的校正（histen）。在 Mac 上它让 2 kHz 以上低 17 到 20 dB，削弱低音，并把左右声道混在一起。`desktop.inc` 的 `macmony_sound()` 让扬声器不经过这一步，通话仍保留降噪。

声音走单独的 virtio 串口 `moe.n4tsu.droidmony.snd`，worker 以 `@sound 路径` 告诉应用。每段数据以五个 32 位小端整数开头：`MPCM`、流编号、采样率、`声道数 | 格式<<8`、字节数，之后是采样。格式 1 至 4 为 s16、f32、s24、s32。

鸿蒙应用开始录音时，客体发送 `MMIC`（不带采样），采样率为 0 表示结束。应用只在这段时间打开 Mac 的麦克风，并以 `MPCM` 送回。客体部分见 `vm/guest/sound.py`，Mac 部分见 `App/Sound.swift`。没有麦克风权限时，鸿蒙录到的是静音。

电脑固件在 `chip_prod/etc/audio` 里另有一份声音策略，优先于上游修改的 `vendor` 那份。其中的 fast 通道需要华为的声音芯片，应用打开它会失败，所以 `desktop.inc` 对这一份做同样的修改。

### 原生分辨率、鼠标和滚动

「原生」清晰度让客体使用 Mac 屏幕的实际像素，密度为每点 160 dpi，所以画面不拉伸，控件大小与 Mac 一致。它只在 GPU 加速时生效，软件渲染改用「均衡」。

`vm/guest/pointer.py` 中的鼠标消息：

- `M 0 x y`：移动若干像素。
- `M 3 x y`：经左上角把指针放到指定像素，应用只在开始时使用一次。
- `M 2 y x`：滚动，120 为滚轮的一格。libinput 会忽略滚轮的前半格，因此鼠标通过 quirks 声明为 scroll point，并设置 `MOUSE_DPI`。

设备节点用 `mkfifo` 一次建好权限。权限的末几位表示设备类型，若先创建再修改，HarmonyOS 有时会认不出鼠标。

华为的 `pc.mouse.predictInsertion` 插件会在鼠标的两次报告之间插入预测位移，使指针移动的距离无法预测。`desktop.inc` 关闭它之后，每一步固定移动 dpi/264.16 像素，指针因此始终与 Mac 的重合。

鼠标指针由 Mac 绘制，所以没有虚拟机画面的延迟。`pointer.py` 每次开机取出固件里的指针图片，以 `shape N 图片` 发给应用，再在客体里换成空白图片，并在鼠标移动时查询需要的形状，以 `cursor N` 告诉应用。应用用收到的图片作为 Mac 的指针，仓库和应用里都不含这些图片。N 是 HarmonyOS 的 `POINTER_STYLE`，-1 表示隐藏。没有收到的形状使用 Mac 自带的，再没有就由 HarmonyOS 绘制。HarmonyOS 启动时就会读取第一张图片，所以必须在它解压后立即替换。

### 画面撕裂的原因

客体的所有画面都画在同一块内存里，QEMU 收到命令后才复制。下一帧常常先画了进去，Mac 看到的就是两帧各一部分。`screen.py` 在每帧之后提交一个空命令并等待它的 fence，命令按顺序执行，此时复制已经完成。软件渲染没有这种命令，保持原样。

### 刘海两侧的屏幕

macOS 自带的全屏总是让刘海两侧保持黑色。`App/FullScreen.swift` 改用一个覆盖整个屏幕的无边框窗口，可以在设置中关闭。HarmonyOS 能通过 `display_manager_config.xml` 的 `defaultDisplayCutoutPath` 得知刘海的位置，但实测最大化的窗口不会避开它，所以没有写入。

### 壁纸全黑的原因

电脑的主题几乎都用视频做壁纸，默认主题也是，而且只能由电脑自带的硬件解码器播放。虚拟机没有它，壁纸就一直是黑色。每个主题都带有静态图片，所以 `desktop.inc` 把主题描述改成静态主题的写法。HarmonyOS 会把正在使用的主题复制到 `/data/service/el1/public/themes`，已有的数据盘在下次启动时一并修正。

### 120 Hz 显示

QEMU 的 VNC 每 30 毫秒才刷新一次，并且每发送一小段就移动整幅剩余画面，实测只有约 31 帧。内置 QEMU 增加了 `shm-display` 设备（`qemu.patch` 中的 `ui/shm-display.c`）：客体更新画面后立即把变化的行写入共享内存，经本地 socket 通知应用。`App/Screen.swift` 把画面转成 IOSurface 直接交给图层，不再为每帧重建界面。

应用把 Mac 屏幕的刷新率（60 至 120）经 `MACMONY_HZ` 和 `drmy.hz` 传给客体。软件渲染固定为 60 Hz。鸿蒙电脑默认把大部分界面限制在 60 Hz，所以加速时把系统自带的「120」刷新率模式设为默认值（`persist.rosen.sethgmrefreshratemode.enabled=2`）。恢复模式和 Homebrew 的 QEMU 仍使用 VNC。

### 首次设置的重启测试

使用已初始化的用户数据盘重启，等到出现欢迎按钮，点击进入语言选择。继续到地区选择后验证上一步，避免仅根据启动动画、背景或运行标志判断成功。测试账户激活前请由使用者自己确认协议。

手机首次设置中的激活异常页由客体启动程序在每次开机时写入的 `gen/sys_prod/etc/oobe/oobe_page.json` 跳过，只删除 `activation_lock`、`activation_lock_fail`、`recover_key`、`recovery_key_cloud` 四个页面，不替换原厂向导。用 `compat-data.img` 副本验证时，向导会从欢迎页经过语言、地区、快速启用、协议与声明、隐私、WLAN，继续到锁屏密码和华为账号登录，不再停留在「设备激活异常」。账号登录、服务条款和后续激活仍由使用者本人处理，未验证进入桌面。该文件位于临时 `gen` 层，每次开机重新生成。

在开发机上，手机向导加载资源时会反复产生 THREAD_BLOCK_6S，日志记录的实际检查间隔只有 30 ms。参考[框架的定时器实现](https://github.com/openharmony/ability_ability_runtime/blob/master/frameworks/native/appkit/dfr/watchdog.cpp)，参数以千分比表示。客体启动脚本将其设置为 3000，软件渲染下每 9 秒检查一次，并移除上游对单个应用的例外。该设置只影响虚拟机内的应用无响应检测。对开机向导或桌面应用都没有修改二进制文件。

### 仅用于恢复模式的内核要求

本机验证使用面向 QEMU virt 的 Linux 6.12.52，4 KiB 页、零加载偏移、未压缩 ARM64 Image，启用 initramfs、PL011、simpledrm、DRM fbdev、原生 Binder 设备（关闭 BinderFS）、OpenHarmony AccessToken、RAM 块设备、devtmpfs、PCI、virtio-blk、virtio-input、evdev、EROFS 和 ext4。如果 virtio PCI/块驱动是模块，在 Image 同目录提供匹配的 virtio_pci_legacy_dev.ko、virtio_pci_modern_dev.ko、virtio_pci.ko 和 virtio_blk.ko。不要使用真实手机分区或 Mac 的系统盘。内核仅作为虚拟机启动输入。

- linuxvm.py 配置无网络的虚拟机，使用 默认 4 个虚拟 CPU、4 GiB 内存，不共享 Mac 目录。仅恢复实验在虚拟机内使用开发用 permissive 策略。主机安全设置不变。
- vm/scanout.S 经 QEMU fw_cfg 选择 RAMFB，向未改动的 Linux Image 转交启动参数。虚拟设备树为 simpledrm 预留 8 MiB。恢复环境通过 vm/dispatch.S 启动原版 updater。vm/input.cpp 对接 HDI 输入接口，将不透明 ARGB 帧适配为 simpledrm 支持的 XRGB 并刷新显示。该适配只用于恢复环境。
- vm/stage.c 在完整系统实验中装入匹配的 virtio 模块，挂载只读系统分区与单独的数据盘并执行原版 init。完整系统仍需要服务、设备驱动、图形合成和输入适配。
- prepare.py 和 volume.sh 为早期 CLI 提取实验保留。图形版的虚拟机直接使用分区，不需要创建 APFS 稀疏卷。

### 音量

鸿蒙的媒体音量和 Mac 的音量双向同步，启动时以 Mac 为准。客体内的 `macmony_volume`（`volume.c`）一直运行，每 200 ms 读取一次音量和静音状态，变化时由 `volume.py` 发出 `@guest volume 0-100 0/1`；反方向由 App 发送 `volume N M`。鸿蒙只允许外部程序按 15 级设置（`SetVolume`），直接设置百分比的 `SetVolumeDegree` 会被拒绝，所以同一级之内的差别不算变化。静音时鸿蒙报告 0，此时保留 Mac 原来的音量。

为避免声音被降低两次，`desktop.inc` 的 `macmony_full_level()` 把 `sys_prod/etc/audio/audio_volume_config.xml` 中 MUSIC 的曲线改为 0 dB，只由 Mac 调节。`system` 里的同名文件和 `chip_prod` 里的 `volume_point.xml` 在这台电脑上不起作用。没有音量调节的输出（例如部分 HDMI 显示器）由 Macmony 自己调节播放音量。逻辑在 `App/Volume.swift`，测试为 `make volume-test`。

### 快捷键和剪贴板

`App/MacKeys.swift` 把 Mac 的快捷键换成鸿蒙的，不依赖界面，测试为 `make keys-test`。重做发送 Ctrl+Y，因为鸿蒙的文本编辑器把 Ctrl+Shift+Z 当作撤销。Command+Delete 只删除一个词：先选中整行再删除的做法在文件管理器里可能删掉文件。

Mac 的剪贴板只在按下粘贴键时读取，而且只有内容比鸿蒙里的更新时才发送。文字经 `moe.n4tsu.droidmony.clip` 串口传入，不写入磁盘，由 `macmony_clip`（`clip.c`）放进鸿蒙的剪贴板，成功后才送出粘贴键。从鸿蒙复制到 Mac 还不支持。

### 安装应用包

"安装 .hap…" 启动 `worker package`（`sideload.py`）。`hapsign.py` 在 Mac 上为未签名的包签名，格式移植自 Droidmony 的 `Signer.kt`（AGPL-3.0），密钥和签名运算使用 macOS 自带的 `/usr/bin/openssl`。密钥首次使用时生成，保存在数据目录的 `sign/`，根证书的私钥用完即弃。已签名的包保留原签名。

每次开机，证书随 initrd 中的 `/sideload` 传入，`vm/guest/sideload.py` 把它追加到 `trusted_root_ca.json` 和 `trusted_apps_sources.json` 的覆盖层，原有条目和 HarmonyOS 的签名检查均不变。应用包经专用的 `moe.n4tsu.droidmony.hap` 串口传入，该通道只接受编号的包并执行固定的 `bm install`，不能读取文件或执行其他命令。

可用 DevEco Studio 的 `hap-sign-tool.jar verify-app` 检查签名结果。

### 参考及来源

参考 [HarmonyMac 的架构说明](https://github.com/0x535a/HarmonyMac) 和 [Droidmony 的设计文档](https://github.com/NarYuki/Droidmony/blob/main/docs/how-it-works.md)。正常启动使用 [iDroidmony 客体](https://github.com/ZONGRUICHD-Rd/iDroidmony/tree/v0.1.1/ios/guest)。Macmony 自行实现 macOS 的虚拟机管理、画面接收和输入处理。QEMU 接口参考 [fw_cfg 规范](https://www.qemu.org/docs/master/specs/fw_cfg.html) 和 [RAMFB 实现](https://github.com/qemu/qemu/blob/master/hw/display/ramfb.c)。

恢复 Shell 构建依赖 [Droidmony 固定版本](https://github.com/NarYuki/Droidmony/tree/8cfea2bbe1c7e734a45596714e7a24f1494798f9)，上游为 AGPL-3.0。build-reference.sh 下载上游或读取 DROIDMONY_SRC，在 build/ref 下构建原版 msh 和仅用于 Unicorn 的变体。修改版在模拟器层接收 SVC，避免依赖 Linux 的 seccomp。包内 Source 目录附上上游运行时源码、修改、脚本和许可。请勿在模拟器外运行此变体。Unicorn 后端不提供完整安全隔离。

App/Macmony.icon 和备用图标来自项目所有者提供的设计。

### 内核构建实验

`sh vm/fetch-driver.sh` 获取并校验 [OpenHarmony AccessToken 驱动](https://github.com/openharmony/kernel_linux_5.10/tree/2d4c72dffe4a20fe9e3892713ce10b659a78981a/drivers/accesstokenid) 的 GPL 源码。单独的 ARM64 Linux 构建环境中，`vm/kernel.sh` 接收干净的临时 Linux 6.12 源码树、输出目录和依赖目录三个绝对路径。依赖目录中除驱动文件外还需提供名为 base-config 的兼容内核配置。脚本对临时源码树添加任务字段和驱动，适配 6.12 原型要求，启用 Binder、DMA heap、virtio 与 simpledrm。请勿在有未提交改动的内核源码树中运行。此实验尚未提供通用的预编译内核，构建应用时不会自动构建内核。

下载器对每个设备单独加锁。速度由最近 12 秒的传输量估算，包括尚未完成写入的网络分段。续传时从最后一个完整分段开始。下载期间可切换到另一台设备，侧栏保留任务进度。设备照片和应用图标均由项目所有者提供。

手机恢复模式使用 720×1620 的 RAMFB，经专用临时目录中的 Unix 套接字传给原生窗口，不开放 TCP 端口。App/Devices 下的透明设备素材仅用于界面和边框。vm/binder.sh 在内核中为每笔 Binder 事务记录发送者的真实 AccessToken 和进程号，原有的服务权限检查仍由鸿蒙处理。
