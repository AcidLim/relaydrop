#include "relaydrop_channel.h"

#include <commctrl.h>
#include <shlobj.h>
#include <shellapi.h>
#include <wincred.h>

#include <algorithm>
#include <utility>

// 托盘回调消息与图标 ID。
constexpr UINT kTrayCallbackMessage = WM_APP + 0x52;
constexpr UINT kTrayIconId = 1;
constexpr UINT kTrayMenuCommandBase = 1000;

namespace {

// UTF-8（Dart 字符串） <-> UTF-16（Win32 API）。
std::wstring Utf8ToWide(const std::string& text) {
  if (text.empty()) return std::wstring();
  int size = MultiByteToWideChar(CP_UTF8, 0, text.data(),
                                 static_cast<int>(text.size()), nullptr, 0);
  if (size <= 0) return std::wstring();
  std::wstring wide(static_cast<size_t>(size), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.data(),
                      static_cast<int>(text.size()), wide.data(), size);
  return wide;
}

std::string WideToUtf8(const std::wstring& text) {
  if (text.empty()) return std::string();
  int size = WideCharToMultiByte(CP_UTF8, 0, text.data(),
                                 static_cast<int>(text.size()), nullptr, 0,
                                 nullptr, nullptr);
  if (size <= 0) return std::string();
  std::string utf8(static_cast<size_t>(size), '\0');
  WideCharToMultiByte(CP_UTF8, 0, text.data(),
                      static_cast<int>(text.size()), utf8.data(), size,
                      nullptr, nullptr);
  return utf8;
}

void CopyToBuffer(wchar_t* buffer, size_t capacity, const std::wstring& text) {
  size_t count = std::min(capacity - 1, text.size());
  std::copy_n(text.begin(), count, buffer);
  buffer[count] = L'\0';
}

const flutter::EncodableValue* MapValue(const flutter::EncodableMap& map,
                                        const char* key) {
  auto it = map.find(flutter::EncodableValue(key));
  return it == map.end() ? nullptr : &it->second;
}

std::string StringArg(const flutter::EncodableValue* arguments,
                      const char* key) {
  if (!arguments) return std::string();
  const auto* map = std::get_if<flutter::EncodableMap>(arguments);
  if (!map) return std::string();
  const auto* value = MapValue(*map, key);
  if (!value) return std::string();
  const auto* text = std::get_if<std::string>(value);
  return text ? *text : std::string();
}

bool BoolArg(const flutter::EncodableValue* arguments, const char* key,
             bool fallback) {
  if (!arguments) return fallback;
  const auto* map = std::get_if<flutter::EncodableMap>(arguments);
  if (!map) return fallback;
  const auto* value = MapValue(*map, key);
  if (!value) return fallback;
  const auto* flag = std::get_if<bool>(value);
  return flag ? *flag : fallback;
}

// 拖拽子类化：Flutter 子窗口收到 WM_DROPFILES 时转发给通道。
LRESULT CALLBACK DropSubclassProc(HWND window, UINT message, WPARAM wparam,
                                  LPARAM lparam, UINT_PTR subclass_id,
                                  DWORD_PTR reference_data) {
  if (message == WM_DROPFILES) {
    auto* channel = reinterpret_cast<RelayDropChannel*>(reference_data);
    channel->HandleMessage(window, message, wparam, lparam);
    return 0;
  }
  if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(window, DropSubclassProc, subclass_id);
  }
  return DefSubclassProc(window, message, wparam, lparam);
}

// 系统文件/目录选择对话框。取消时返回空列表且 *cancelled=true；
// 对话框本身失败时返回空列表且 *failed=true（Dart 侧降级）。
std::vector<std::string> PickPaths(HWND owner, bool allow_multiple,
                                   bool pick_folder, bool* cancelled,
                                   bool* failed) {
  *cancelled = false;
  *failed = false;
  std::vector<std::string> paths;

  IFileOpenDialog* dialog = nullptr;
  HRESULT hr = CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog));
  if (FAILED(hr) || !dialog) {
    *failed = true;
    return paths;
  }

  DWORD options = 0;
  dialog->GetOptions(&options);
  options |= FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST;
  if (allow_multiple) options |= FOS_ALLOWMULTISELECT;
  if (pick_folder) options |= FOS_PICKFOLDERS;
  dialog->SetOptions(options);
  dialog->SetTitle(pick_folder ? L"选择接收目录" : L"选择要发送的文件");

  hr = dialog->Show(owner);
  if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) {
    *cancelled = true;
    dialog->Release();
    return paths;
  }
  if (FAILED(hr)) {
    *failed = true;
    dialog->Release();
    return paths;
  }

  if (allow_multiple && !pick_folder) {
    IShellItemArray* items = nullptr;
    if (SUCCEEDED(dialog->GetResults(&items)) && items) {
      DWORD count = 0;
      items->GetCount(&count);
      for (DWORD i = 0; i < count; ++i) {
        IShellItem* item = nullptr;
        if (SUCCEEDED(items->GetItemAt(i, &item)) && item) {
          PWSTR path = nullptr;
          if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &path)) &&
              path) {
            paths.push_back(WideToUtf8(path));
            CoTaskMemFree(path);
          }
          item->Release();
        }
      }
      items->Release();
    }
  } else {
    IShellItem* item = nullptr;
    if (SUCCEEDED(dialog->GetResult(&item)) && item) {
      PWSTR path = nullptr;
      if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &path)) && path) {
        paths.push_back(WideToUtf8(path));
        CoTaskMemFree(path);
      }
      item->Release();
    }
  }
  dialog->Release();
  return paths;
}

constexpr wchar_t kRunKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kAutostartValueName[] = L"RelayDrop";

bool AutostartIsEnabled() {
  HKEY key = nullptr;
  if (RegOpenKeyExW(HKEY_CURRENT_USER, kRunKey, 0, KEY_QUERY_VALUE, &key) !=
      ERROR_SUCCESS) {
    return false;
  }
  DWORD type = 0;
  DWORD size = 0;
  LSTATUS status =
      RegQueryValueExW(key, kAutostartValueName, nullptr, &type, nullptr,
                       &size);
  RegCloseKey(key);
  return status == ERROR_SUCCESS && size > 0;
}

bool AutostartSetEnabled(bool enabled, bool silent = true) {
  HKEY key = nullptr;
  if (RegOpenKeyExW(HKEY_CURRENT_USER, kRunKey, 0, KEY_SET_VALUE, &key) !=
      ERROR_SUCCESS) {
    return false;
  }
  bool ok = false;
  if (enabled) {
    wchar_t exe_path[MAX_PATH] = {};
    DWORD length = GetModuleFileNameW(nullptr, exe_path, MAX_PATH);
    if (length > 0 && length < MAX_PATH) {
      std::wstring command = L"\"" + std::wstring(exe_path) + L"\"";
      if (silent) {
        command += L" --hidden";
      }
      ok = RegSetValueExW(
               key, kAutostartValueName, 0, REG_SZ,
               reinterpret_cast<const BYTE*>(command.c_str()),
               static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t))) ==
           ERROR_SUCCESS;
    }
  } else {
    LSTATUS status = RegDeleteValueW(key, kAutostartValueName);
    ok = status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND;
  }
  RegCloseKey(key);
  return ok;
}

std::wstring CredentialTarget(const std::string& key) {
  return L"RelayDrop/" + Utf8ToWide(key);
}

// 托盘图标固定 GUID：Windows 以 GUID 识别图标身份，用户把
// 图标从溢出区拖到任务栏的偏好能跨安装目录保留；只用
// uID 时身份绑 exe 路径，CI 包解压到新目录会被当新图标
// 默认藏进溢出区，看起来像没有托盘图标。
constexpr GUID kTrayIconGuid = {0x7d3a9c41,
                                0x5b2e,
                                0x4f8a,
                                {0x9c, 0x1d, 0x2e, 0x6a, 0x8b, 0x4f, 0x0d, 0x53}};

// 代码生成托盘图标（仓库无 .ico 资产、二进制推不上来）：
// 32x32 品牌色圆角方块 + 白色纸飞机三角。生成失败返回
// nullptr，调用方回退系统默认图标。
HICON CreateTrayIcon() {
  constexpr int kSize = 32;
  BITMAPINFO info{};
  info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  info.bmiHeader.biWidth = kSize;
  info.bmiHeader.biHeight = -kSize;  // 自上而下
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  info.bmiHeader.biCompression = BI_RGB;
  void* bits = nullptr;
  HDC screen = GetDC(nullptr);
  HBITMAP color = CreateDIBSection(screen, &info, DIB_RGB_COLORS, &bits,
                                   nullptr, 0);
  ReleaseDC(nullptr, screen);
  if (!color || !bits) {
    if (color) DeleteObject(color);
    return nullptr;
  }
  auto* pixels = static_cast<DWORD*>(bits);
  for (int y = 0; y < kSize; ++y) {
    for (int x = 0; x < kSize; ++x) {
      // 圆角矩形（半径 7）内填品牌色 #0E7C86，外透明。
      const int cx = x < 7 ? 7 : (x > kSize - 8 ? kSize - 8 : x);
      const int cy = y < 7 ? 7 : (y > kSize - 8 ? kSize - 8 : y);
      const int dx = x - cx;
      const int dy = y - cy;
      DWORD argb = 0x00000000;
      if (dx * dx + dy * dy <= 49) {
        argb = 0xFF0E7C86;
        // 白色纸飞机：右上三角 + 左下折线，粗略多边形判定。
        const bool wing = x >= 8 && x <= 24 && y >= 8 && y <= 24 &&
                          (x - 8) + (y - 8) <= 16 && x - y >= -2;
        const bool fold = x >= 10 && x <= 17 && y >= 15 && y <= 24 &&
                          (y - 15) <= (x - 10);
        if (wing || fold) argb = 0xFFFFFFFF;
      }
      pixels[y * kSize + x] = argb;
    }
  }
  // 1bpp 掩码：全 0（用 alpha 通道决定透明）。
  HBITMAP mask = CreateBitmap(kSize, kSize, 1, 1, nullptr);
  ICONINFO icon_info{};
  icon_info.fIcon = TRUE;
  icon_info.hbmColor = color;
  icon_info.hbmMask = mask;
  HICON icon = CreateIconIndirect(&icon_info);
  DeleteObject(color);
  if (mask) DeleteObject(mask);
  return icon;
}

void FillTrayIdentity(NOTIFYICONDATAW* data, HWND window) {
  data->cbSize = sizeof(*data);
  data->hWnd = window;
  data->uID = kTrayIconId;
  data->guidItem = kTrayIconGuid;
}

}  // namespace

RelayDropChannel::RelayDropChannel(HWND window,
                                   flutter::BinaryMessenger* messenger)
    : window_(window) {
  taskbar_created_message_ = RegisterWindowMessageW(L"TaskbarCreated");
  DragAcceptFiles(window_, TRUE);

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "relaydrop/windows",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

RelayDropChannel::~RelayDropChannel() {
  RemoveTrayIcon();
  if (tray_icon_) DestroyIcon(tray_icon_);
}

void RelayDropChannel::AttachDropTarget(HWND flutter_view) {
  if (!flutter_view) return;
  DragAcceptFiles(flutter_view, TRUE);
  SetWindowSubclass(flutter_view, DropSubclassProc, 1,
                    reinterpret_cast<DWORD_PTR>(this));
}

void RelayDropChannel::NotifyDart(const std::string& method,
                                  const flutter::EncodableValue& arguments) {
  channel_->InvokeMethod(
      method, std::make_unique<flutter::EncodableValue>(arguments));
}

bool RelayDropChannel::AddOrUpdateTrayIcon() {
  if (!tray_icon_) tray_icon_ = CreateTrayIcon();
  NOTIFYICONDATAW data{};
  FillTrayIdentity(&data, window_);
  data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_GUID;
  data.uCallbackMessage = kTrayCallbackMessage;
  data.hIcon = tray_icon_ ? tray_icon_
                          : LoadIconW(nullptr, IDI_APPLICATION);
  CopyToBuffer(data.szTip, ARRAYSIZE(data.szTip), tooltip_);
  DWORD message = tray_visible_ ? NIM_MODIFY : NIM_ADD;
  bool ok = Shell_NotifyIconW(message, &data) != FALSE;
  if (!ok && message == NIM_MODIFY) {
    // 图标可能已被 Explorer 重启清掉：MODIFY 失败时补一次 ADD。
    ok = Shell_NotifyIconW(NIM_ADD, &data) != FALSE;
  }
  if (ok) {
    // 声明回调版本 4：lParam 低字是事件、高字是图标 ID。
    NOTIFYICONDATAW version{};
    FillTrayIdentity(&version, window_);
    version.uFlags = NIF_GUID;
    version.uVersion = NOTIFYICON_VERSION_4;
    Shell_NotifyIconW(NIM_SETVERSION, &version);
    tray_visible_ = true;
    return true;
  }
  OutputDebugStringW(L"RelayDrop: Shell_NotifyIcon NIM_ADD failed\n");
  tray_visible_ = false;
  return false;
}

void RelayDropChannel::RemoveTrayIcon() {
  if (!tray_visible_) return;
  NOTIFYICONDATAW data{};
  FillTrayIdentity(&data, window_);
  data.uFlags = NIF_GUID;
  Shell_NotifyIconW(NIM_DELETE, &data);
  tray_visible_ = false;
}

void RelayDropChannel::ShowTrayMenu() {
  HMENU menu = CreatePopupMenu();
  if (!menu) return;
  for (size_t i = 0; i < menu_.size(); ++i) {
    const TrayMenuItem& item = menu_[i];
    if (item.id == "separator" || item.label == L"-") {
      AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    } else {
      UINT flags = MF_STRING | (item.enabled ? MF_ENABLED : MF_GRAYED);
      AppendMenuW(menu, flags, kTrayMenuCommandBase + static_cast<UINT>(i),
                  item.label.c_str());
    }
  }
  POINT cursor{};
  GetCursorPos(&cursor);
  SetForegroundWindow(window_);
  UINT command = static_cast<UINT>(TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, cursor.x, cursor.y, 0, window_,
      nullptr));
  PostMessageW(window_, WM_NULL, 0, 0);
  DestroyMenu(menu);
  if (command >= kTrayMenuCommandBase &&
      command - kTrayMenuCommandBase < menu_.size()) {
    NotifyDart("onTrayMenuItem",
               flutter::EncodableValue(
                   menu_[command - kTrayMenuCommandBase].id));
  }
}

void RelayDropChannel::HandleDroppedFiles(HDROP drop) {
  UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
  flutter::EncodableList paths;
  for (UINT i = 0; i < count; ++i) {
    UINT length = DragQueryFileW(drop, i, nullptr, 0);
    if (length == 0) continue;
    std::wstring path(static_cast<size_t>(length) + 1, L'\0');
    if (DragQueryFileW(drop, i, path.data(), length + 1) > 0) {
      path.resize(length);
      paths.push_back(flutter::EncodableValue(WideToUtf8(path)));
    }
  }
  DragFinish(drop);
  if (!paths.empty()) {
    NotifyDart("onFilesDropped", flutter::EncodableValue(paths));
  }
}

std::optional<LRESULT> RelayDropChannel::HandleMessage(HWND window,
                                                       UINT message,
                                                       WPARAM wparam,
                                                       LPARAM lparam) {
  if (message == kTrayCallbackMessage) {
    UINT event = LOWORD(lparam);  // NOTIFYICON_VERSION_4 打包格式
    if (event == WM_LBUTTONUP) {
      NotifyDart("onTrayClicked", flutter::EncodableValue());
    } else if (event == WM_RBUTTONUP || event == WM_CONTEXTMENU) {
      ShowTrayMenu();
    } else if (event == NIN_BALLOONUSERCLICK) {
      NotifyDart("onNotificationTap",
                 flutter::EncodableValue(last_notification_payload_));
    }
    return 0;
  }
  if (message == WM_DROPFILES) {
    HandleDroppedFiles(reinterpret_cast<HDROP>(wparam));
    return 0;
  }
  if (message == WM_CLOSE && close_to_tray_ && tray_visible_) {
    ShowWindow(window_, SW_HIDE);
    NotifyDart("onCloseIntercepted", flutter::EncodableValue());
    return 0;
  }
  if (taskbar_created_message_ != 0 &&
      message == taskbar_created_message_ && tray_visible_) {
    // Explorer 重启后托盘图标被清：重新添加。
    tray_visible_ = false;
    AddOrUpdateTrayIcon();
    return 0;
  }
  (void)window;
  return std::nullopt;
}

void RelayDropChannel::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  const flutter::EncodableValue* arguments = call.arguments();

  auto success_bool = [&result](bool value) {
    result->Success(flutter::EncodableValue(value));
  };

  if (method == "trayShow" || method == "traySetTooltip" ||
      method == "traySetMenu") {
    if (method == "traySetTooltip") {
      if (arguments) {
        if (const auto* text = std::get_if<std::string>(arguments)) {
          tooltip_ = Utf8ToWide(*text);
        }
      }
    } else {
      if (method == "trayShow") {
        std::string tooltip = StringArg(arguments, "tooltip");
        if (!tooltip.empty()) tooltip_ = Utf8ToWide(tooltip);
      }
      const flutter::EncodableList* menu_list = nullptr;
      if (arguments) {
        if (const auto* map = std::get_if<flutter::EncodableMap>(arguments)) {
          const auto* value = MapValue(*map, "menu");
          if (value) menu_list = std::get_if<flutter::EncodableList>(value);
        } else {
          menu_list = std::get_if<flutter::EncodableList>(arguments);
        }
      }
      if (menu_list) {
        menu_.clear();
        for (const auto& entry : *menu_list) {
          const auto* item = std::get_if<flutter::EncodableMap>(&entry);
          if (!item) continue;
          TrayMenuItem tray_item;
          if (const auto* id = MapValue(*item, "id")) {
            if (const auto* text = std::get_if<std::string>(id)) {
              tray_item.id = *text;
            }
          }
          if (const auto* label = MapValue(*item, "label")) {
            if (const auto* text = std::get_if<std::string>(label)) {
              tray_item.label = Utf8ToWide(*text);
            }
          }
          if (const auto* enabled = MapValue(*item, "enabled")) {
            if (const auto* flag = std::get_if<bool>(enabled)) {
              tray_item.enabled = *flag;
            }
          }
          menu_.push_back(std::move(tray_item));
        }
      }
    }
    success_bool(AddOrUpdateTrayIcon());
    return;
  }

  if (method == "trayHide") {
    RemoveTrayIcon();
    success_bool(true);
    return;
  }

  if (method == "notify") {
    // 气泡挂在托盘图标上：图标不在时先补一个。
    if (!tray_visible_) AddOrUpdateTrayIcon();
    last_notification_payload_ = StringArg(arguments, "payload");
    NOTIFYICONDATAW data{};
    FillTrayIdentity(&data, window_);
    data.uFlags = NIF_INFO | NIF_GUID;
    data.dwInfoFlags = NIIF_INFO;
    CopyToBuffer(data.szInfoTitle, ARRAYSIZE(data.szInfoTitle),
                 Utf8ToWide(StringArg(arguments, "title")));
    CopyToBuffer(data.szInfo, ARRAYSIZE(data.szInfo),
                 Utf8ToWide(StringArg(arguments, "body")));
    success_bool(Shell_NotifyIconW(NIM_MODIFY, &data) != FALSE);
    return;
  }

  if (method == "showWindow" || method == "presentWindow") {
    ShowWindow(window_, IsIconic(window_) ? SW_RESTORE : SW_SHOW);
    if (method == "presentWindow") {
      SetForegroundWindow(window_);
      BringWindowToTop(window_);
    }
    success_bool(true);
    return;
  }
  if (method == "hideWindow") {
    ShowWindow(window_, SW_HIDE);
    success_bool(true);
    return;
  }
  if (method == "setCloseToTray") {
    if (arguments) {
      if (const auto* flag = std::get_if<bool>(arguments)) {
        close_to_tray_ = *flag;
      }
    }
    success_bool(true);
    return;
  }
  if (method == "quit") {
    RemoveTrayIcon();
    success_bool(true);
    DestroyWindow(window_);
    return;
  }

  if (method == "pickFiles" || method == "pickDirectory") {
    bool pick_folder = method == "pickDirectory";
    bool allow_multiple =
        !pick_folder && BoolArg(arguments, "allowMultiple", true);
    bool cancelled = false;
    bool failed = false;
    std::vector<std::string> paths =
        PickPaths(window_, allow_multiple, pick_folder, &cancelled, &failed);
    if (failed) {
      result->Error("pick_failed", "系统文件对话框不可用");
      return;
    }
    if (pick_folder) {
      if (cancelled || paths.empty()) {
        result->Success(flutter::EncodableValue());
      } else {
        result->Success(flutter::EncodableValue(paths.front()));
      }
      return;
    }
    flutter::EncodableList list;
    for (const auto& path : paths) {
      list.push_back(flutter::EncodableValue(path));
    }
    result->Success(flutter::EncodableValue(list));
    return;
  }

  if (method == "autostartIsEnabled") {
    success_bool(AutostartIsEnabled());
    return;
  }
  if (method == "autostartSetEnabled") {
    bool enabled = false;
    bool silent = true;
    if (arguments) {
      if (const auto* flag = std::get_if<bool>(arguments)) {
        enabled = *flag;
      } else if (const auto* map =
                     std::get_if<flutter::EncodableMap>(arguments)) {
        enabled = BoolArg(arguments, "enabled", false);
        silent = BoolArg(arguments, "silent", true);
        (void)map;
      }
    }
    success_bool(AutostartSetEnabled(enabled, silent));
    return;
  }

  if (method == "secureRead" || method == "secureDelete") {
    std::string key;
    if (arguments) {
      if (const auto* text = std::get_if<std::string>(arguments)) {
        key = *text;
      }
    }
    std::wstring target = CredentialTarget(key);
    if (method == "secureDelete") {
      BOOL ok = CredDeleteW(target.c_str(), CRED_TYPE_GENERIC, 0);
      success_bool(ok != FALSE ||
                   GetLastError() == ERROR_NOT_FOUND);
      return;
    }
    PCREDENTIALW credential = nullptr;
    if (CredReadW(target.c_str(), CRED_TYPE_GENERIC, 0, &credential) &&
        credential) {
      std::string value(
          reinterpret_cast<const char*>(credential->CredentialBlob),
          credential->CredentialBlobSize);
      CredFree(credential);
      result->Success(flutter::EncodableValue(value));
      return;
    }
    if (GetLastError() == ERROR_NOT_FOUND) {
      result->Success(flutter::EncodableValue());
      return;
    }
    result->Error("secure_read_failed", "凭据管理器读取失败");
    return;
  }

  if (method == "secureWrite") {
    std::string key = StringArg(arguments, "key");
    std::string value = StringArg(arguments, "value");
    std::wstring target = CredentialTarget(key);
    CREDENTIALW credential{};
    credential.Type = CRED_TYPE_GENERIC;
    credential.TargetName = const_cast<LPWSTR>(target.c_str());
    credential.CredentialBlobSize = static_cast<DWORD>(value.size());
    credential.CredentialBlob =
        reinterpret_cast<LPBYTE>(const_cast<char*>(value.data()));
    credential.Persist = CRED_PERSIST_LOCAL_MACHINE;
    credential.UserName = const_cast<LPWSTR>(L"RelayDrop");
    if (CredWriteW(&credential, 0)) {
      success_bool(true);
    } else {
      result->Error("secure_write_failed", "凭据管理器写入失败");
    }
    return;
  }

  result->NotImplemented();
}
