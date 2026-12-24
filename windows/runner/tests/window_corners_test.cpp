#include "../win32_window.h"

#include <dwmapi.h>

#include <cstdio>
#include <cstdlib>
#include <string>

void Check(bool passed, const char* operation) {
  if (passed) return;
  std::fprintf(stderr, "FAIL: %s\n", operation);
  std::exit(1);
}

void CheckCorners(HWND window, bool native, bool rounded) {
  HRGN region = ::CreateRectRgn(0, 0, 0, 0);
  Check(region != nullptr, "allocate probe");
  const int shape = ::GetWindowRgn(window, region);
  if (native || !rounded) {
    Check(shape == ERROR, "no GDI clipping");
  } else {
    RECT bounds = {};
    Check(::GetWindowRect(window, &bounds) != 0, "get bounds");
    const LONG width = bounds.right - bounds.left;
    const LONG height = bounds.bottom - bounds.top;
    Check(shape == COMPLEXREGION, "rounded region");
    Check(!::PtInRegion(region, 0, 0) &&
              !::PtInRegion(region, width - 1, height - 1), "corners excluded");
    Check(::PtInRegion(region, width - 1, height / 2) &&
              ::PtInRegion(region, width / 2, height - 1), "last pixels retained");
  }
  ::DeleteObject(region);
  if (native) {
    DWORD preference = 0;
    Check(SUCCEEDED(::DwmGetWindowAttribute(window, 33, &preference,
                                             sizeof(preference))), "read DWM");
    Check(preference == (rounded ? 2u : 1u), "DWM rounding preference");
  }
}

int main() {
  Win32Window runner;
  Check(runner.Create(L"Sourin corner test", {32, 32}, {380, 240}), "create");
  const HWND window = runner.GetHandle();
  const std::string mode = runner.WindowCornerMode();
  Check(mode == "dwm" || mode == "region", "default corner mode");
  const bool native = mode == "dwm";
  Check((::GetWindowLongPtr(window, GWL_STYLE) & WS_THICKFRAME) != 0,
        "preserve resize frame");
  CheckCorners(window, native, true);
  RECT restored = {};
  Check(::GetWindowRect(window, &restored) != 0, "initial bounds");
  MONITORINFO monitor = {};
  monitor.cbSize = sizeof(monitor);
  Check(::GetMonitorInfo(::MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST),
                         &monitor) != 0, "monitor bounds");
  for (const RECT& rect : {monitor.rcWork, restored, monitor.rcMonitor, restored}) {
    Check(::SetWindowPos(window, nullptr, rect.left, rect.top,
                         rect.right - rect.left, rect.bottom - rect.top,
                         SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED) != 0,
          "toggle filled bounds");
    CheckCorners(window, native, ::EqualRect(&rect, &restored) != 0);
  }
  return 0;
}
