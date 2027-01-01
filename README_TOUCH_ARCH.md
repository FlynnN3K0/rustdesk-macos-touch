# RustDesk macOS Native Multi-Touch & Dynamic 3:2 Virtual Display（方案 B）

## 1. 背景与痛点

用安卓平板（如小米平板 8 Pro，25091RP04C，3:2 比例 3200×2136）远控 macOS 时，体验远不如远控 Windows：

- **Windows 被控端**：原生支持 Touch Injection（`TOUCH_INJECTION`），多点触控事件可以直接注入为系统触摸，配合 Windows 的平滑滚动与惯性，手指跟手度接近本地。
- **macOS 被控端（26 及更早）**：系统层面**没有触屏 HID**——CGEvent 的 mouse event 没有原生 multi-touch 语义，触摸板手势（两指滚动、惯性、三指拖拽）无法被简单映射成鼠标滚轮；文本框命中、辅助功能焦点等也缺少对应通道。
- 结果就是：平板上拖不动、滚不顺、点不中文本框，远控 macOS 像在用一只没有惯性的滚球鼠标。

本方案（方案 B）在 RustDesk 内部打通一条「安卓原生多点触控 → macOS 系统级事件注入 + 动态 3:2 虚拟屏」的完整链路，让 Android 客户端在工具栏上直接切换 Native Touch 与 3:2 Virtual Display。

## 2. 整体架构与数据流

```
┌───────────────────────────── Android 平板端 ──────────────────────────────┐
│  Flutter Listener（多点触控手势，坐标归一化到 [0,1]）                       │
│        │                                                                  │
│        ▼                                                                  │
│  session_send_pointer  JSON 通道（复用现有 pointer 消息，无需新 FFI）        │
└────────┼─────────────────────────────────────────────────────────────────┘
         │  Protobuf 编码
         ▼
┌───────────────────────────── 协议层 ──────────────────────────────────────┐
│  TouchEvent（message.proto）                                               │
│    ├─ contact = 5（每个触点的 id / x / y / pressure）                      │
│    └─ Misc 新增：                                                          │
│         virtual_display_control = 40（动态 3:2 虚拟屏开关/分辨率）          │
│         text_input_focus = 41（请求弹起/收起安卓软键盘）                    │
└────────┼─────────────────────────────────────────────────────────────────┘
         │  RustDesk 会话内转发（被控端）
         ▼
┌───────────────────────────── macOS 被控端 ─────────────────────────────────┐
│  CGEvent 注入（真实触摸语义，非滚轮模拟）                                   │
│  SmoothScroll（像素级惯性平滑滚动，融合 CanvasHost）                       │
│  AX HitTest（辅助功能命中检测，定位文本框/可聚焦控件）                      │
│  CGVirtualDisplay（运行时动态创建 3:2 虚拟屏，无私有头文件依赖）            │
└────────┼─────────────────────────────────────────────────────────────────┘
         │  text_input_focus = 41 回传
         ▼
┌───────────────────────────── Android 客户端 ──────────────────────────────┐
│  TextInputFocus 事件 → 自动弹起/收起安卓软键盘（Auto-Keyboard）            │
└───────────────────────────────────────────────────────────────────────────┘
```

关键点：**复用 `session_send_pointer` 的 JSON 通道**承载触控数据，`flutter_rust_bridge` 无需重新生成（维护者本地无法跑 codegen，这是方案 B 成立的前提之一）。

## 3. 核心改动清单

### 3.1 协议层

文件：`libs/base/protos/message.proto`

- `TouchEvent.contact = 5`：承载每个触点的 id、归一化坐标、压力值，支持多点触控。
- `Misc.virtual_display_control = 40`：控制动态 3:2 虚拟屏（开关、分辨率协商）。
- `Misc.text_input_focus = 41`：被控端检测到文本框获得焦点后，通知安卓端弹起软键盘。
- 触控数据走既有 `session_send_pointer` JSON 通道，**无需重新生成 `flutter_rust_bridge`**。

### 3.2 macOS 被控端

新增/修改文件：

- `src/platform/macos_touch/macos_touch_bridge.h`
- `src/platform/macos_touch/macos_touch_bridge.mm`
- `src/platform/macos_touch.rs`
- `build.rs`（新增 ObjC++ 编译目标）
- `src/server/input_service.rs`（事件分发）
- `src/server/connection.rs`（消息路由）

实现要点：

1. **融合 CanvasHost 的像素级惯性平滑滚动**：触摸滚动手势转换为逐像素的平滑滚动 + 惯性衰减，替代生硬的滚轮步进。
2. **手势分类器**：单指拖拽 / 双指滚动 / 捏合缩放 / 三指拖拽等手势在注入前完成分类。
3. **运行时 `CGVirtualDisplay`**：动态创建 3:2 虚拟屏，**无私有头文件依赖**（不依赖 Apple 未公开的 header，保证跨 macOS 版本可编译）。
4. **融合 Y700 `TouchNative.h` 的 8 槽位防粘连状态机**：8 个触点槽位跟踪触点生命周期，防止触点抬起丢失导致的"粘连"。
5. **`KbAuto` 辅助功能文本框命中检测**：通过 AX（Accessibility）HitTest 判断手指位置是否命中文本框，命中则回传 `text_input_focus`。

编译验证：已在 `dove`（macOS x86_64）上用 Apple `clang++ -std=c++17 -fobjc-arc -Wall -Wextra -c` 完成**零错误零警告**编译验证。

### 3.3 Android 客户端

新增/修改文件：

- `src/client/io_loop.rs`（协议收发）
- `src/ui_session_interface.rs`（会话接口）
- `src/flutter.rs`（FFI 转发）
- `flutter/lib/models/input_model.dart`（触控输入模型）
- `flutter/lib/models/model.dart`（模型注册）
- `flutter/lib/mobile/pages/remote_page.dart`（远控页面 UI）

UI 变化：

- 工具栏新增 **Native Touch 开关**（启用原生多点触控注入）。
- 工具栏新增 **3:2 Virtual Display 开关**（启用动态 3:2 虚拟屏）。
- 收到 `text_input_focus` 事件时**自动弹起/收起安卓软键盘**（Auto-Keyboard）。

## 4. GitHub Actions 云端构建与部署步骤

1. Fork `rustdesk/rustdesk`。
2. 添加自己的远端并推送分支：

   ```bash
   git remote add mine <YOUR_REPO_URL>
   git push -u mine feat/macos-native-touch
   ```

3. 在仓库 Actions 页面触发工作流 **`Build RustDesk macOS Native Touch`**（对应 `.github/workflows/build-touch.yml`）：
   - `macos-touch-bridge-check`：先用 `clang++ -std=c++17 -fobjc-arc -Wall -Wextra -c` 单独编译 ObjC++ 桥接层，30 秒内快速失败暴露语法/头文件问题；
   - `build-macos-x64`：构建 macOS x86_64 release app；
   - `build-android-arm64`：构建 Android arm64 release APK。
4. 下载产物：**`macOS x86_64`** 与 **`Android arm64`** 两个 artifact，分别安装到 macOS 被控端与安卓平板端。

## 5. 致谢与参考项目

- [rustdesk/rustdesk](https://github.com/rustdesk/rustdesk) — 基础框架与远控协议。
- [The-Fried-Fish/CanvasHost](https://github.com/The-Fried-Fish/CanvasHost) — macOS 像素级惯性平滑滚动方案的来源。
- [bobsixsixsix-boop/legion-y700-macos](https://github.com/bobsixsixsix-boop/legion-y700-macos) — Y700 `TouchNative.h` 8 槽位防粘连状态机的参考。
- [yzddmr6/onepluspad-2pro-macos](https://github.com/yzddmr6/onepluspad-2pro-macos) — 一加平板 2 Pro 远控 macOS 的触控实践参考。