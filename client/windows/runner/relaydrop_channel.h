#ifndef RUNNER_RELAYDROP_CHANNEL_H_
#define RUNNER_RELAYDROP_CHANNEL_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <memory>
#include <optional>
#include <string>
#include <vector>

// RelayDrop Windows 原生能力通道（MethodChannel
// "relaydrop/windows"，Dart 侧见
// client/lib/platform/windows/windows_channel.dart）。
//
// 实现：系统托盘（Shell_NotifyIcon）+ 气泡通知、关窗最小化
// 到托盘、拖拽文件到窗口、系统文件/目录选择对话框
// （IFileOpenDialog）、开机自启（HKCU Run 注册表）、
// 凭据管理器安全存储（CredWrite/CredRead）。
class RelayDropChannel {
 public:
  RelayDropChannel(HWND window, flutter::BinaryMessenger* messenger);
  ~RelayDropChannel();

  RelayDropChannel(const RelayDropChannel&) = delete;
  RelayDropChannel& operator=(const RelayDropChannel&) = delete;

  // 挂拖拽接收到 Flutter 子窗口（它盖住客户区，拖放消息
  // 落在子窗口上，需要子类化转发）。
  void AttachDropTarget(HWND flutter_view);

  // 处理顶层窗口消息；返回空表示不处理，交给默认流程。
  std::optional<LRESULT> HandleMessage(HWND window, UINT message,
                                       WPARAM wparam, LPARAM lparam);

 private:
  struct TrayMenuItem {
    std::string id;
    std::wstring label;
    bool enabled = true;
  };

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  bool AddOrUpdateTrayIcon();
  void RemoveTrayIcon();
  void ShowTrayMenu();
  void NotifyDart(const std::string& method,
                  const flutter::EncodableValue& arguments);
  void HandleDroppedFiles(HDROP drop);

  HWND window_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;

  bool tray_visible_ = false;
  HICON tray_icon_ = nullptr;  // 代码生成的托盘图标，析构释放
  bool close_to_tray_ = false;
  std::wstring tooltip_ = L"RelayDrop";
  std::vector<TrayMenuItem> menu_;
  std::string last_notification_payload_;
  UINT taskbar_created_message_ = 0;
};

#endif  // RUNNER_RELAYDROP_CHANNEL_H_
