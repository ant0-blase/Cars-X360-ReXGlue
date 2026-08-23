// cars_x360 - ReXGlue Recompiled Project
//
// Customize your app by overriding virtual hooks from rex::ReXApp.

#pragma once

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <thread>
#include <vector>

#include <rex/logging.h>
#include <rex/rex_app.h>
#include <rex/system/interfaces/graphics.h>
#include <rex/ui/presenter.h>

class CarsX360App : public rex::ReXApp {
 public:
  using rex::ReXApp::ReXApp;

  static std::unique_ptr<rex::ui::WindowedApp> Create(
      rex::ui::WindowedAppContext& ctx) {
    return std::unique_ptr<CarsX360App>(new CarsX360App(ctx, "cars_x360",
        PPCImageConfig));
  }

 protected:
  void OnLoadXexImage(std::string& xex_image) override {
    // Linux paths are case-sensitive; the retail disc spells this name with
    // an uppercase D and must not rely on a compatibility symlink.
    xex_image = "game:\\Default.xex";
  }

  void OnPostLaunchModule(rex::system::XThread* thread) override {
    (void)thread;
    frame_capture_stop_.store(false, std::memory_order_release);
    frame_capture_thread_ = std::thread([this]() { CaptureFirstGuestFrame(); });
  }

  void OnShutdown() override {
    frame_capture_stop_.store(true, std::memory_order_release);
    if (frame_capture_thread_.joinable()) {
      frame_capture_thread_.join();
    }
  }

  // Override virtual hooks for customization:
  // void OnPostInitLogging() override {}
  // void OnPreSetup(rex::RuntimeConfig& config) override {}
  // void OnLoadXexImage(std::string& xex_image) override {}
  // void OnPostLoadXexImage() override {}
  // void OnPostSetup() override {}
  // void OnCreateDialogs(rex::ui::ImGuiDrawer* drawer) override {}
  // std::unique_ptr<rex::ui::ImGuiDialog> CreateAchievementsOverlay() override;
  // std::unique_ptr<rex::ui::AchievementNotificationDialog>
  // CreateAchievementNotificationDialog() override;
  // void OnShutdown() override {}
  // void OnConfigurePaths(rex::PathConfig& paths) override {}

 private:
  void CaptureFirstGuestFrame() {
    // The presenter capture API is thread-safe. Poll briefly because this hook
    // runs just before the suspended guest main thread is resumed.
    bool saw_guest_output = false;
    for (unsigned attempt = 0;
         attempt < 1200 && !frame_capture_stop_.load(std::memory_order_acquire);
         ++attempt) {
      auto* current_runtime = runtime();
      auto* graphics = current_runtime ? current_runtime->graphics_system() : nullptr;
      auto* presenter = graphics ? graphics->presenter() : nullptr;
      rex::ui::RawImage image;
      if (presenter && presenter->CaptureGuestOutput(image)) {
        const size_t minimum_stride = size_t(image.width) * 4;
        const size_t required_size = image.height
                                         ? image.stride * size_t(image.height - 1) + minimum_stride
                                         : 0;
        if (!image.width || !image.height || image.stride < minimum_stride ||
            image.data.size() < required_size) {
          REXLOG_ERROR(
              "[GPU] guest output capture returned invalid storage: {}x{}, "
              "stride={}, bytes={}",
              image.width, image.height, image.stride, image.data.size());
          return;
        }

        uint64_t checksum = 1469598103934665603ull;
        size_t non_black_pixels = 0;
        uint8_t minimum_channel = 255;
        uint8_t maximum_channel = 0;
        for (uint32_t y = 0; y < image.height; ++y) {
          const uint8_t* row = image.data.data() + image.stride * size_t(y);
          for (uint32_t x = 0; x < image.width; ++x) {
            const uint8_t* pixel = row + size_t(x) * 4;
            non_black_pixels += (pixel[0] | pixel[1] | pixel[2]) != 0;
            for (unsigned channel = 0; channel < 3; ++channel) {
              minimum_channel = std::min(minimum_channel, pixel[channel]);
              maximum_channel = std::max(maximum_channel, pixel[channel]);
              checksum = (checksum ^ pixel[channel]) * 1099511628211ull;
            }
          }
        }

        if (!saw_guest_output) {
          saw_guest_output = true;
          REXLOG_INFO("[GPU] first guest output submitted");
          REXLOG_INFO(
              "[GPU] FIRST PRESENT: guest output reached the host presenter; "
              "resolution={}x{}, stride={}",
              image.width, image.height, image.stride);
        }

        // The first capturable surface may precede the first meaningful draw.
        // Keep polling instead of saving an all-black/flat host presentation as
        // if it were the requested visible guest frame.
        if (!non_black_pixels || maximum_channel < 16 ||
            unsigned(maximum_channel - minimum_channel) < 8) {
          std::this_thread::sleep_for(std::chrono::milliseconds(25));
          continue;
        }

        REXLOG_INFO(
            "[GPU] FIRST VISIBLE GUEST FRAME: non_black={}/{}, "
            "channel_range={}-{}, rgb_fnv1a={:016X}",
            non_black_pixels, size_t(image.width) * image.height, minimum_channel,
            maximum_channel, checksum);

        const char* capture_path = std::getenv("CARS_CAPTURE_FIRST_FRAME");
        if (capture_path && *capture_path) {
          const std::filesystem::path output_path(capture_path);
          std::error_code directory_error;
          if (!output_path.parent_path().empty()) {
            std::filesystem::create_directories(output_path.parent_path(), directory_error);
          }
          std::ofstream output(output_path, std::ios::binary | std::ios::trunc);
          if (!directory_error && output) {
            output << "P6\n" << image.width << ' ' << image.height << "\n255\n";
            std::vector<uint8_t> rgb(size_t(image.width) * image.height * 3);
            for (uint32_t y = 0; y < image.height; ++y) {
              const uint8_t* source = image.data.data() + image.stride * size_t(y);
              uint8_t* destination = rgb.data() + size_t(y) * image.width * 3;
              for (uint32_t x = 0; x < image.width; ++x) {
                destination[size_t(x) * 3 + 0] = source[size_t(x) * 4 + 0];
                destination[size_t(x) * 3 + 1] = source[size_t(x) * 4 + 1];
                destination[size_t(x) * 3 + 2] = source[size_t(x) * 4 + 2];
              }
            }
            output.write(reinterpret_cast<const char*>(rgb.data()),
                         static_cast<std::streamsize>(rgb.size()));
            if (output) {
              REXLOG_INFO("[GPU] captured first guest frame to {}", output_path.string());
            } else {
              REXLOG_ERROR("[GPU] failed while writing guest frame to {}",
                           output_path.string());
            }
          } else {
            REXLOG_ERROR("[GPU] could not create guest frame capture {}",
                         output_path.string());
          }
        }
        return;
      }
      std::this_thread::sleep_for(std::chrono::milliseconds(25));
    }

    if (!frame_capture_stop_.load(std::memory_order_acquire)) {
      if (saw_guest_output) {
        REXLOG_WARN("[GPU] guest output stayed black/flat for 30 seconds");
      } else {
        REXLOG_WARN("[GPU] no guest output became capturable within 30 seconds");
      }
    }
  }

  std::atomic<bool> frame_capture_stop_{false};
  std::thread frame_capture_thread_;
};
