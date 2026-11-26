#include "flutter_window.h"

#include <optional>
#include <filesystem>
#include <shellapi.h>

#include <flutter/standard_method_codec.h>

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
  diagnostics_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "bloxawys/diagnostics",
          &flutter::StandardMethodCodec::GetInstance());
  diagnostics_channel_->SetMethodCallHandler([](const auto& call, auto result) {
    if (call.method_name() != "environment") {
      result->NotImplemented();
      return;
    }
    SYSTEM_INFO info{};
    GetNativeSystemInfo(&info);
    const char* architecture = "unknown";
    switch (info.wProcessorArchitecture) {
      case PROCESSOR_ARCHITECTURE_AMD64:
        architecture = "x64";
        break;
      case PROCESSOR_ARCHITECTURE_ARM64:
        architecture = "arm64";
        break;
      case PROCESSOR_ARCHITECTURE_INTEL:
        architecture = "x86";
        break;
    }
    using flutter::EncodableValue;
    result->Success(EncodableValue(flutter::EncodableMap{
        {EncodableValue("appVersion"), EncodableValue(FLUTTER_VERSION)},
        {EncodableValue("architecture"), EncodableValue(architecture)},
    }));
  });
  updater_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "bloxawys/updater",
          &flutter::StandardMethodCodec::GetInstance());
  updater_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() != "launchInstaller") {
      result->NotImplemented();
      return;
    }
    const auto* path = std::get_if<std::string>(call.arguments());
    if (path == nullptr) {
      result->Error("invalid_installer");
      return;
    }
    const auto installer = std::filesystem::u8path(*path);
    if (!installer.is_absolute() || installer.filename() != L"bloxawys-setup.exe") {
      result->Error("invalid_installer");
      return;
    }
    HWND window = GetHandle();
    const auto status = ShellExecuteW(window, L"open", installer.c_str(),
                                     nullptr, nullptr, SW_SHOWNORMAL);
    if (reinterpret_cast<INT_PTR>(status) <= 32) {
      result->Error("installer_launch_failed");
      return;
    }
    result->Success();
    PostMessageW(window, WM_CLOSE, 0, 0);
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (updater_channel_) {
    updater_channel_->SetMethodCallHandler(nullptr);
    updater_channel_.reset();
  }
  if (diagnostics_channel_) {
    diagnostics_channel_->SetMethodCallHandler(nullptr);
    diagnostics_channel_.reset();
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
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
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
