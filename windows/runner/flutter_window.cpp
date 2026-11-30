#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  tray_ = std::make_unique<TrayIcon>(GetHandle(), flutter_controller_->engine()->messenger(),
                                     L"Anoya");
  tray_->on_toggle_window = [this]() { ToggleWindow(); };
  tray_->on_show_window = [this]() { BringToFront(); };
  // Closing inline inside TrackPopupMenuEx's modal loop hangs engine shutdown.
  tray_->on_quit = [this]() {
    quitting_ = true;
    PostMessageW(GetHandle(), WM_CLOSE, 0, 0);
  };

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    if (!start_hidden_) {
      this->Show();
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  tray_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

UINT FlutterWindow::ShowWindowMessage() {
  static const UINT message = RegisterWindowMessageW(L"Anoya.ShowWindow");
  return message;
}

void FlutterWindow::ToggleWindow() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  if (IsWindowVisible(hwnd) && !IsIconic(hwnd)) {
    ShowWindow(hwnd, SW_HIDE);
  } else {
    BringToFront();
  }
}

void FlutterWindow::BringToFront() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  ShowWindow(hwnd, IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
  SetForegroundWindow(hwnd);
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (tray_ && tray_->HandleMessage(message, wparam, lparam)) {
    return 0;
  }

  if (message == ShowWindowMessage()) {
    BringToFront();
    return 0;
  }

  if (message == WM_COPYDATA) {
    const auto* data = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (data && data->dwData == kOpenLinkData && tray_) {
      BringToFront();
      tray_->OpenLink(std::string(static_cast<const char*>(data->lpData), data->cbData));
      return TRUE;
    }
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_CLOSE:
      if (!quitting_) {
        ShowWindow(hwnd, SW_HIDE);
        return 0;
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
