#include <atomic>
#include <cassert>
#include <chrono>
#include <condition_variable>
#include <functional>
#include <iostream>
#include <mutex>
#include <optional>
#include <thread>

#define FML_DCHECK(condition) assert(condition)
#include "engine_timer_exact.inc"

using Clock = std::chrono::high_resolution_clock;
using namespace std::chrono_literals;

struct CallbackSignal {
  std::mutex mutex;
  std::condition_variable changed;
  int calls = 0;
  Clock::time_point first;

  void Fire() {
    std::lock_guard<std::mutex> lock(mutex);
    if (calls++ == 0) first = Clock::now();
    changed.notify_all();
  }

  bool Wait(std::chrono::milliseconds limit) {
    std::unique_lock<std::mutex> lock(mutex);
    return changed.wait_for(lock, limit, [&] { return calls > 0; });
  }
};

int main() {
  int failed = 0;
  // The production timer is already waiting when an earlier future deadline
  // replaces its original deadline. A spurious wake must not fire it early.
  for (int attempt = 0; attempt < 3; ++attempt) {
    CallbackSignal signal;
    flutter::TimerThread timer([&] { signal.Fire(); });
    timer.ScheduleAt(Clock::now() + 600ms);
    timer.Start();
    std::this_thread::sleep_for(60ms);
    const auto expected = Clock::now() + 30ms;
    timer.ScheduleAt(expected);
    const bool woke = signal.Wait(250ms);
    timer.Stop();
    const bool passed = woke && signal.first >= expected;
    std::cout << "earlier-future-deadline " << attempt << " " << passed << '\n';
    if (!passed) ++failed;
  }
  {
    CallbackSignal signal;
    flutter::TimerThread timer([&] { signal.Fire(); });
    timer.Start();
    std::this_thread::sleep_for(60ms);
    const auto expected = Clock::now() + 30ms;
    timer.ScheduleAt(expected);
    const bool woke = signal.Wait(250ms);
    timer.Stop();
    const bool passed = woke && signal.first >= expected;
    std::cout << "parked-timer-new-deadline " << passed << '\n';
    if (!passed) ++failed;
  }
  {
    CallbackSignal signal;
    flutter::TimerThread timer([&] { signal.Fire(); });
    const auto expected = Clock::now() + 90ms;
    timer.ScheduleAt(expected);
    timer.Start();
    std::this_thread::sleep_for(30ms);
    timer.ScheduleAt(Clock::now() + 600ms);
    const bool woke = signal.Wait(250ms);
    timer.Stop();
    const bool passed = woke && signal.first >= expected;
    std::cout << "later-deadline-keeps-earlier " << passed << '\n';
    if (!passed) ++failed;
  }
  {
    std::atomic<int> calls{0};
    flutter::TimerThread timer([&] { ++calls; });
    timer.Start();
    std::this_thread::sleep_for(30ms);
    const auto start = Clock::now();
    timer.Stop();
    const bool passed = Clock::now() - start < 250ms && calls == 0;
    std::cout << "stop-parked-without-callback " << passed << '\n';
    if (!passed) ++failed;
  }
  return failed == 0 ? 0 : 1;
}
