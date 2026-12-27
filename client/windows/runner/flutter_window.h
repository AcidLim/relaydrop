#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>

#include "relaydrop_channel.h"
#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  // |start_hidden| 为真时（开机自启带 --hidden）首帧不显示窗口，只进托盘；
  // 托盘注册失败时 Dart 集成层会 presentWindow 降级显示。
  explicit FlutterWindow(const flutter::DartProject& project,
                         bool start_hidden = false);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // 静默启动：首帧回调不 Show，避免把 main 的隐藏顶回去。
  bool start_hidden_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // RelayDrop 原生能力通道（托盘/通知/拖拽/文件选择等）。
  std::unique_ptr<RelayDropChannel> relaydrop_channel_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
