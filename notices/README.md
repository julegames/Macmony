# 第三方代码和素材

这里列出 Macmony 源码版 使用的主要组件。各项许可只适用于对应的代码和资源。

- [Droidmony](https://github.com/NarYuki/Droidmony/tree/8cfea2bbe1c7e734a45596714e7a24f1494798f9) 的运行时使用 [AGPL-3.0](Droidmony-AGPL-3.0.txt)。Macmony 的 build-reference.sh 为 Unicorn 环境修改了 main.cc 的系统调用处理方式，改由模拟器截获调用。应用内 Contents/Resources/Source 提供原版运行时、修改后的 main-unicorn.cc、构建脚本及许可。固件机型和华为下载地址参考同一版本的 Firmware.kt。`hapsign.py` 移植自同一版本的 Signer.kt，同样适用 AGPL-3.0，源码随应用放在 Contents/Resources/Source。
- [iDroidmony v0.1.1](https://github.com/ZONGRUICHD-Rd/iDroidmony/tree/a6cef246bb6b3aa2d47d4608f46430f91b525c4a) 提供 Linux 客体组件。`vm/guest/build-host.sh` 构建经过调整的客体启动程序，读取指定显示密度，调整应用无响应检查间隔，移除单个应用的超时例外，适配电脑版图形驱动和设备编号，保留华为的首次设置页面和原始 AppKit 库，并按上游写入 `sys_prod/etc/oobe/oobe_page.json` 以删除激活锁及恢复密钥相关页面（与 Droidmony 相同的四个页面键）。应用的 `Contents/Resources/guest` 中包含对应的 AGPL-3.0 许可、修改后的客体源码和构建脚本。运行时从[上游发布包](https://github.com/ZONGRUICHD-Rd/iDroidmony/releases/tag/v0.1.1)单独读取内核、驱动镜像和数据盘模板。各部分的来源和许可见上游项目。
- [Unicorn 2.1.4](https://github.com/unicorn-engine/unicorn/tree/2.1.4) 为恢复命令提供 ARM64 指令模拟。[COPYING](Unicorn-COPYING) · [COPYING.LGPL2](Unicorn-COPYING.LGPL2) · [COPYING_GLIB](Unicorn-COPYING_GLIB)。发布页提供同版本上游源码包，运行应用不需要另行下载它。
- [pyelftools 0.32](https://github.com/eliben/pyelftools/tree/v0.32) 用于解析 ELF，见[许可](pyelftools.txt)。[PyInstaller 6.16.0](https://github.com/pyinstaller/pyinstaller/tree/v6.16.0) 用于打包，见[许可及引导程序例外](PyInstaller.txt)。Python 许可随应用放在 Contents/Resources/Notices。
- [OpenHarmony AccessToken](https://github.com/openharmony/kernel_linux_5.10/tree/2d4c72dffe4a20fe9e3892713ce10b659a78981a/drivers/accesstokenid) 的驱动仅由内核构建脚本按需获取。来源和修改见 vm/fetch-driver.sh、vm/kernel.sh 和 vm/binder.sh。内核和驱动源码不随应用二进制分发。
- [HarmonyMac](https://github.com/0x535a/HarmonyMac) 提供架构参考。恢复环境使用本机安装的 QEMU、dtc 和 e2fsprogs。
- GPU 加速组件位于应用的 `Contents/Resources/gpu`：[QEMU 11.2.0](https://download.qemu.org/qemu-11.2.0.tar.xz)（GPL-2.0）和 [virglrenderer](https://github.com/utmapp/virglrenderer/tree/dd0652b13e589c4c124ea79123a3adcd85173f4f)（MIT）经过修改，补丁和构建脚本在 `Contents/Resources/Source/gpu`。同时包含 MoltenVK（Apache-2.0）、libepoxy、pixman、libslirp、GLib（LGPL-2.1）、gettext 的 libintl（LGPL-2.1）、PCRE2 和 libfdt。许可和版本见 `gpu/notices`。分发应用时需一并提供 QEMU、GLib 和 libintl 的对应源码。
- 其中的 MoltenVK 1.4.2（Apache-2.0）经过修改：链接时加入了 `vm/gpu/metal_reads.cpp`，用于修正读取当前颜色附件的着色器，以及与 Metal 类型重名的变量。修改方法见 `vm/gpu/build.sh`。
- 图标、机型照片与银色边框由项目作者提供。设备及系统相关商标归各自权利人所有。仓库和应用不含 HarmonyOS 固件。
