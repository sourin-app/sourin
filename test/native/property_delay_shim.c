// Test-only forwarding shim; no product build references this file.
#include <windows.h>
static volatile LONG active;
static volatile LONG delay_ms;
static volatile LONG read_thread;
__declspec(dllexport) void test_set_delay(DWORD value) { InterlockedExchange(&delay_ms, value); }
__declspec(dllexport) LONG test_active_reads(void) { return InterlockedCompareExchange(&active, 0, 0); }
__declspec(dllexport) DWORD test_read_thread(void) { return InterlockedCompareExchange(&read_thread, 0, 0); }
__declspec(dllexport) char *mpv_get_property_string(void *ctx, const char *name) {
  HMODULE real = GetModuleHandleW(L"mpv_property_real.dll");
  typedef char *(__cdecl *get_property_fn)(void *, const char *);
  get_property_fn get = (get_property_fn)GetProcAddress(real, "mpv_get_property_string");
  if (!get) return NULL;
  InterlockedIncrement(&active);
  InterlockedExchange(&read_thread, GetCurrentThreadId());
  Sleep((DWORD)InterlockedCompareExchange(&delay_ms, 0, 0));
  char *result = get(ctx, name);
  InterlockedDecrement(&active);
  return result;
}
