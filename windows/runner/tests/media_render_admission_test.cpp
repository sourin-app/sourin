// Includes the exact generated production NotifyRender/destructor bodies.
// External render/texture APIs are replaced only to control thread ordering.
#include <atomic>
#include <chrono>
#include <functional>
#include <future>
#include <iostream>
#include <map>
#include <memory>
#include <mutex>
#include <thread>
#include "thread_pool.h"

using namespace std::chrono_literals;
struct RenderContext { bool detached = false; bool freed = false; };
void mpv_render_context_set_update_callback(RenderContext* p, void*, void*) {
  p->detached = true;
}
void mpv_render_context_free(RenderContext* p) {
  if (!p->detached || p->freed) std::terminate();
  p->freed = true;
}
struct Surface { void MakeCurrent(bool) {} };
struct Registrar {
  int64_t unregistered = 0;
  Registrar* texture_registrar() { return this; }
  void UnregisterTexture(int64_t id, std::function<void()> callback) {
    unregistered = id;
    callback();
  }
};
class VideoOutput {
 public:
  explicit VideoOutput(ThreadPool* pool, Registrar* registrar)
      : registrar_(registrar), thread_pool_ref_(pool) {}
  ~VideoOutput();
  void NotifyRender();
  void CheckAndResize() { if (resize) resize(); }
  void Render() { if (render) render(); }
  std::function<void()> resize, render;
  void* handle_ = nullptr;
  RenderContext* render_context_ = nullptr;
  int64_t texture_id_ = 0;
  Registrar* registrar_;
  ThreadPool* thread_pool_ref_;
  std::atomic<bool> destroyed_{false};
  std::mutex render_admission_mutex_, textures_mutex_;
  std::map<int, int> texture_variants_, textures_, pixel_buffer_textures_;
  std::unique_ptr<Surface> surface_manager_;
};
#include "generated_video_lifetime.inc"

bool CallbackDoesNotWaitForRaster() {
  ThreadPool worker(1);
  Registrar registrar;
  VideoOutput output(&worker, &registrar);
  std::mutex surface;
  std::promise<void> drawn, raster_locked, unblock;
  auto raster_ready = raster_locked.get_future();
  auto release = unblock.get_future().share();
  auto drawing = worker.Post([&] {
    std::lock_guard<std::mutex> lock(surface);
    drawn.set_value();
    release.wait();
  });
  drawn.get_future().wait();
  auto raster = std::async(std::launch::async, [&] {
    std::lock_guard<std::mutex> texture_lock(output.textures_mutex_);
    raster_locked.set_value();
    std::lock_guard<std::mutex> surface_lock(surface);
  });
  raster_ready.wait();
  auto callback = std::async(std::launch::async, [&] { output.NotifyRender(); });
  bool passed = callback.wait_for(500ms) == std::future_status::ready;
  // Release the substituted render API even on RED, so the test exits cleanly.
  unblock.set_value();
  callback.get(); raster.get(); drawing.get();
  return passed;
}

bool PendingResizeIsDrained() {
  ThreadPool worker(1);
  Registrar registrar;
  RenderContext context;
  auto output = std::make_unique<VideoOutput>(&worker, &registrar);
  output->render_context_ = &context;
  output->texture_id_ = 1;
  std::promise<void> gate, queued;
  auto release = gate.get_future().share();
  worker.Post([&] { queued.set_value(); release.wait(); });
  queued.get_future().wait();
  auto* live = output.get();
  int resizes = 0, renders = 0;
  output->resize = [live, &resizes] { ++resizes; live->texture_id_ = 2; };
  output->render = [&renders] { ++renders; };
  output->NotifyRender();
  auto closing = std::async(std::launch::async, [&] { output.reset(); });
  const auto end = std::chrono::steady_clock::now() + 2s;
  while (!live->destroyed_ && std::chrono::steady_clock::now() < end)
    std::this_thread::yield();
  const bool fenced = live->destroyed_;
  // The destructor is held at the worker drain: late callbacks must be ignored.
  if (fenced) live->NotifyRender();
  gate.set_value();
  closing.get();
  return fenced && resizes == 1 && renders == 1 && registrar.unregistered == 2 &&
         context.detached && context.freed;
}

bool NoTextureStillFreesContext() {
  ThreadPool worker(1);
  Registrar registrar;
  RenderContext context;
  { VideoOutput output(&worker, &registrar); output.render_context_ = &context; }
  return registrar.unregistered == 0 && context.detached && context.freed;
}

int main() {
  const bool progress = CallbackDoesNotWaitForRaster();
  const bool drain = PendingResizeIsDrained();
  const bool empty = NoTextureStillFreesContext();
  std::cout << "callback progresses while raster waits: " << progress << '\n'
            << "shutdown drains resize and rejects late callback: " << drain << '\n'
            << "zero texture releases render context: " << empty << '\n';
  return progress && drain && empty ? 0 : 1;
}
