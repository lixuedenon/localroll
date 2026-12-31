// packages/media_kit_video/windows/video_output.cc
// Changed for Keepnear, see KEEPNEAR.md.
// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#include "video_output.h"

#include <algorithm>

// Limit the frame size to 1080p in software rendering.
// This is for performance reasons & to avoid allocating too much memory.
#define SW_RENDERING_MAX_WIDTH 1920
#define SW_RENDERING_MAX_HEIGHT 1080
#define SW_RENDERING_PIXEL_BUFFER_SIZE \
  (SW_RENDERING_MAX_WIDTH) * (SW_RENDERING_MAX_HEIGHT) * (4)

VideoOutput::VideoOutput(int64_t handle,
                         VideoOutputConfiguration configuration,
                         flutter::PluginRegistrarWindows* registrar,
                         ThreadPool* thread_pool_ref)
    : handle_(reinterpret_cast<mpv_handle*>(handle)),
      width_(configuration.width),
      height_(configuration.height),
      configuration_(configuration),
      registrar_(registrar),
      thread_pool_ref_(thread_pool_ref) {
  // The constructor must be invoked through the thread pool, because
  // |ANGLESurfaceManager| & libmpv render context creation can conflict with
  // the existing |Render| or |Resize| calls from another |VideoOutput|
  // instances (which will result in access violation).
  auto future = thread_pool_ref_->Post([&]() {
    mpv_set_option_string(handle_, "video-sync", "audio");
    mpv_set_option_string(handle_, "video-timing-offset", "0");
    // First try to initialize video playback with hardware acceleration &
    // |ANGLESurfaceManager|, use S/W API as fallback.
    auto is_hardware_acceleration_enabled = false;
    // Attempt to use H/W rendering.
    if (configuration.enable_hardware_acceleration) {
      try {
        // OpenGL context needs to be set before |mpv_render_context_create|.
        surface_manager_ = std::make_unique<ANGLESurfaceManager>(
            static_cast<int32_t>(width_.value_or(1)),
            static_cast<int32_t>(height_.value_or(1)));
        surface_manager_->MakeCurrent(true);
        Resize(width_.value_or(1), height_.value_or(1));
        mpv_opengl_init_params gl_init_params{
            [](auto, auto name) {
              return reinterpret_cast<void*>(eglGetProcAddress(name));
            },
            nullptr,
        };
        mpv_render_param params[] = {
            {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_OPENGL},
            {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl_init_params},
            {MPV_RENDER_PARAM_INVALID, nullptr},
        };
        // Create render context.
        if (mpv_render_context_create(&render_context_, handle_, params) == 0) {
          mpv_render_context_set_update_callback(
              render_context_,
              [](void* context) {
                // Notify Flutter that a new frame is available. The actual
                // rendering will take place in the |Render| method, which will
                // be called by Flutter on the render thread.
                auto that = reinterpret_cast<VideoOutput*>(context);
                that->NotifyRender();
              },
              reinterpret_cast<void*>(this));
          // Set flag to true, indicating that H/W rendering is supported.
          is_hardware_acceleration_enabled = true;
          std::cout << "media_kit: VideoOutput: Using H/W rendering."
                    << std::endl;
        }
      } catch (...) {
        // Do nothing.
        // Likely received an |std::runtime_error| from |ANGLESurfaceManager|,
        // which indicates that H/W rendering is not supported.
      }
    }
    if (!is_hardware_acceleration_enabled) {
      std::cout << "media_kit: VideoOutput: Using S/W rendering." << std::endl;
      // Allocate a "large enough" buffer ahead of time.
      pixel_buffer_ =
          std::make_unique<uint8_t[]>(SW_RENDERING_PIXEL_BUFFER_SIZE);
      Resize(width_.value_or(1), height_.value_or(1));
      mpv_render_param params[] = {
          {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW},
          {MPV_RENDER_PARAM_INVALID, nullptr},
      };
      if (mpv_render_context_create(&render_context_, handle_, params) == 0) {
        mpv_render_context_set_update_callback(
            render_context_,
            [](void* context) {
              // Notify Flutter that a new frame is available. The actual
              // rendering will take place in the |Render| method, which will be
              // called by Flutter on the render thread.
              auto that = reinterpret_cast<VideoOutput*>(context);
              that->NotifyRender();
            },
            reinterpret_cast<void*>(this));
      }
    }
  });
  future.wait();
}

VideoOutput::~VideoOutput() {
  // On the drawing thread: nothing asks for a picture any more and the last
  // texture is taken out. (What is queued behind this sees |destroyed_|.)
  std::shared_ptr<Texture> last;
  thread_pool_ref_
      ->Post([&]() {
        destroyed_ = true;
        if (render_context_ != nullptr) {
          mpv_render_context_set_update_callback(render_context_, nullptr,
                                                 nullptr);
        }
        last = TakeTexture();
      })
      .wait();
  if (last != nullptr) {
    // Flutter's raster thread lets go of it.
    auto released = std::make_shared<std::promise<void>>();
    auto future = released->get_future();
    registrar_->texture_registrar()->UnregisterTexture(
        last->id, [released, last]() { released->set_value(); });
    future.wait();
  }
  // Free (call destructor) |ANGLESurfaceManager| through the thread pool. This
  // will ensure synchronized EGL or ANGLE usage & won't conflict with |Render|
  // or |CheckAndResize| of other |VideoOutput|s.
  thread_pool_ref_->Post([&]() { surface_manager_.reset(nullptr); }).wait();
  thread_pool_ref_->Post([render_context = render_context_]() {
    mpv_render_context_free(render_context);
  });
}

std::shared_ptr<VideoOutput::Texture> VideoOutput::TakeTexture() {
  // Waits for a frame being read on the raster thread to be finished.
  std::lock_guard<std::mutex> lock(texture_mutex_);
  return std::move(texture_);
}

void VideoOutput::UseTexture(std::shared_ptr<Texture> texture) {
  std::lock_guard<std::mutex> lock(texture_mutex_);
  texture_ = std::move(texture);
}

void VideoOutput::NotifyRender() {
  if (destroyed_) {
    return;
  }
  thread_pool_ref_->Post(std::bind(&VideoOutput::CheckAndResize, this));
  thread_pool_ref_->Post(std::bind(&VideoOutput::Render, this));
}

void VideoOutput::Render() {
  // Only changed on this thread: read without the lock.
  if (destroyed_ || texture_ == nullptr) {
    return;
  }
  // H/W
  if (surface_manager_ != nullptr) {
    surface_manager_->Draw([&]() {
      mpv_opengl_fbo fbo{
          0,
          surface_manager_->width(),
          surface_manager_->height(),
          0,
      };
      mpv_render_param params[]{
          {MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
          {MPV_RENDER_PARAM_INVALID, nullptr},
      };
      mpv_render_context_render(render_context_, params);
    });
  }
  // S/W
  if (pixel_buffer_ != nullptr) {
    int32_t size[]{
        static_cast<int32_t>(texture_->pixels.width),
        static_cast<int32_t>(texture_->pixels.height),
    };
    auto pitch = 4 * size[0];
    mpv_render_param params[]{
        {MPV_RENDER_PARAM_SW_SIZE, size},
        {MPV_RENDER_PARAM_SW_FORMAT, "rgb0"},
        {MPV_RENDER_PARAM_SW_STRIDE, &pitch},
        {MPV_RENDER_PARAM_SW_POINTER, pixel_buffer_.get()},
        {MPV_RENDER_PARAM_INVALID, nullptr},
    };
    mpv_render_context_render(render_context_, params);
  }
  try {
    // Notify Flutter that a new frame is available.
    registrar_->texture_registrar()->MarkTextureFrameAvailable(texture_->id);
  } catch (...) {
    // Prevent any redundant exceptions if the texture is unregistered etc.
  }
}

void VideoOutput::SetTextureUpdateCallback(
    std::function<void(int64_t, int64_t, int64_t)> callback) {
  // On the drawing thread: |Resize| there calls it, maybe right now.
  thread_pool_ref_
      ->Post([&]() {
        texture_update_callback_ = callback;
        texture_update_callback_(texture_ == nullptr ? 0 : texture_->id,
                                 GetVideoWidth(), GetVideoHeight());
      })
      .wait();
}

void VideoOutput::SetSize(std::optional<int64_t> width,
                          std::optional<int64_t> height) {
  thread_pool_ref_->Post([&, width, height]() {
    if (width.has_value()) {
      // H/W
      if (surface_manager_ != nullptr) {
        width_ = width.value();
      }
      // S/W
      if (pixel_buffer_ != nullptr) {
        // Limit width if software rendering is being used.
        width_ = std::clamp(width.value(), static_cast<int64_t>(0),
                            static_cast<int64_t>(SW_RENDERING_MAX_WIDTH));
      }
    } else {
      width_ = std::nullopt;
    }
    if (height.has_value()) {
      // H/W
      if (surface_manager_ != nullptr) {
        height_ = height.value();
      }
      // S/W
      if (pixel_buffer_ != nullptr) {
        // Limit width if software rendering is being used.
        height_ = std::clamp(height.value(), static_cast<int64_t>(0),
                             static_cast<int64_t>(SW_RENDERING_MAX_HEIGHT));
      }
    } else {
      height_ = std::nullopt;
    }
  });
}

void VideoOutput::CheckAndResize() {
  if (destroyed_) {
    return;
  }
  // Check if a new texture with different dimensions is needed.
  auto required_width = GetVideoWidth(), required_height = GetVideoHeight();
  if (required_width < 1 || required_height < 1) {
    // Invalid.
    return;
  }
  int64_t current_width = -1, current_height = -1;
  if (surface_manager_ != nullptr) {
    current_width = surface_manager_->width();
    current_height = surface_manager_->height();
  }
  if (pixel_buffer_ != nullptr) {
    current_width = texture_ == nullptr ? 0 : texture_->pixels.width;
    current_height = texture_ == nullptr ? 0 : texture_->pixels.height;
  }
  if (required_width == current_width && required_height == current_height) {
    // No creation of new texture required.
    return;
  }
  Resize(required_width, required_height);
}

void VideoOutput::Resize(int64_t required_width, int64_t required_height) {
  std::cout << required_width << " " << required_height << std::endl;
  // Take the current texture out first: from here on the raster thread gets
  // "no picture" until the new one is complete. The old one is kept by the
  // callback until the raster thread has let go of it.
  if (auto old = TakeTexture()) {
    registrar_->texture_registrar()->UnregisterTexture(old->id, [old]() {
      std::cout << "media_kit: VideoOutput: Free Texture: " << old->id
                << std::endl;
    });
  }
  auto texture = std::make_shared<Texture>();
  // The callbacks below are run by Flutter on the raster thread, for as long
  // as |texture| is registered (so it is alive then, and so is |this|).
  auto raw = texture.get();
  // H/W
  if (surface_manager_ != nullptr) {
    // Destroy internal ID3D11Texture2D & EGLSurface & create new with updated
    // dimensions while preserving previous EGLDisplay & EGLContext.
    surface_manager_->SetSize(static_cast<int32_t>(required_width),
                              static_cast<int32_t>(required_height));
    auto& surface = texture->surface;
    surface.struct_size = sizeof(FlutterDesktopGpuSurfaceDescriptor);
    surface.handle = surface_manager_->handle();
    surface.width = surface.visible_width = surface_manager_->width();
    surface.height = surface.visible_height = surface_manager_->height();
    surface.release_context = nullptr;
    surface.release_callback = [](void*) {};
    surface.format = kFlutterDesktopPixelFormatBGRA8888;
    texture->variant =
        std::make_unique<flutter::TextureVariant>(flutter::GpuSurfaceTexture(
            kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle,
            [this, raw](auto, auto) -> const FlutterDesktopGpuSurfaceDescriptor* {
              std::lock_guard<std::mutex> lock(texture_mutex_);
              // Not in use yet, or no longer: this frame is left out.
              if (texture_.get() != raw) {
                return nullptr;
              }
              surface_manager_->Read();
              return &raw->surface;
            }));
  }
  // S/W
  else if (pixel_buffer_ != nullptr) {
    auto& pixels = texture->pixels;
    pixels.buffer = pixel_buffer_.get();
    pixels.width = static_cast<size_t>(required_width);
    pixels.height = static_cast<size_t>(required_height);
    pixels.release_context = nullptr;
    pixels.release_callback = [](void*) {};
    texture->variant =
        std::make_unique<flutter::TextureVariant>(flutter::PixelBufferTexture(
            [this, raw](size_t, size_t) -> const FlutterDesktopPixelBuffer* {
              std::lock_guard<std::mutex> lock(texture_mutex_);
              return texture_.get() == raw ? &raw->pixels : nullptr;
            }));
  } else {
    return;
  }
  // Register the new texture; only when it is complete is it used.
  texture->id =
      registrar_->texture_registrar()->RegisterTexture(texture->variant.get());
  std::cout << "media_kit: VideoOutput: Create Texture: " << texture->id
            << std::endl;
  const auto id = texture->id;
  UseTexture(std::move(texture));
  // Notify public texture update callback.
  texture_update_callback_(id, required_width, required_height);
}

int64_t VideoOutput::GetVideoWidth() {
  // Fixed width.
  if (width_) {
    return width_.value();
  }
  // Video resolution dependent width.
  int64_t width = 0;
  int64_t height = 0;

  // Nothing is written when there is no video right now (just stopped).
  mpv_node params{};
  if (mpv_get_property(handle_, "video-out-params", MPV_FORMAT_NODE,
                       &params) < 0) {
    return 0;
  }

  int64_t dw = 0, dh = 0, rotate = 0;
  if (params.format == MPV_FORMAT_NODE_MAP && params.u.list != nullptr) {
    for (int32_t i = 0; i < params.u.list->num; i++) {
      char* key = params.u.list->keys[i];
      auto value = params.u.list->values[i];
      if (value.format == MPV_FORMAT_INT64) {
        if (strcmp(key, "dw") == 0) {
          dw = value.u.int64;
        }
        if (strcmp(key, "dh") == 0) {
          dh = value.u.int64;
        }
        if (strcmp(key, "rotate") == 0) {
          rotate = value.u.int64;
        }
      }
    }
    mpv_free_node_contents(&params);
  }

  width = rotate == 0 || rotate == 180 ? dw : dh;
  height = rotate == 0 || rotate == 180 ? dh : dw;

  if (pixel_buffer_ != nullptr) {
    // Make sure |width| & |height| fit between |SW_RENDERING_MAX_WIDTH| &
    // |SW_RENDERING_MAX_HEIGHT| while maintaining aspect-ratio.
    if (width >= SW_RENDERING_MAX_WIDTH) {
      return SW_RENDERING_MAX_WIDTH;
    }
    if (height >= SW_RENDERING_MAX_HEIGHT) {
      return width / height * SW_RENDERING_MAX_HEIGHT;
    }
  }

  return width;
}

int64_t VideoOutput::GetVideoHeight() {
  // Fixed height.
  if (height_) {
    return height_.value();
  }
  // Video resolution dependent height.
  int64_t width = 0;
  int64_t height = 0;

  // Nothing is written when there is no video right now (just stopped).
  mpv_node params{};
  if (mpv_get_property(handle_, "video-out-params", MPV_FORMAT_NODE,
                       &params) < 0) {
    return 0;
  }

  int64_t dw = 0, dh = 0, rotate = 0;
  if (params.format == MPV_FORMAT_NODE_MAP && params.u.list != nullptr) {
    for (int32_t i = 0; i < params.u.list->num; i++) {
      char* key = params.u.list->keys[i];
      auto value = params.u.list->values[i];
      if (value.format == MPV_FORMAT_INT64) {
        if (strcmp(key, "dw") == 0) {
          dw = value.u.int64;
        }
        if (strcmp(key, "dh") == 0) {
          dh = value.u.int64;
        }
        if (strcmp(key, "rotate") == 0) {
          rotate = value.u.int64;
        }
      }
    }
    mpv_free_node_contents(&params);
  }

  width = rotate == 0 || rotate == 180 ? dw : dh;
  height = rotate == 0 || rotate == 180 ? dh : dw;

  if (pixel_buffer_ != NULL) {
    // Make sure |width| & |height| fit between |SW_RENDERING_MAX_WIDTH| &
    // |SW_RENDERING_MAX_HEIGHT| while maintaining aspect-ratio.
    if (height >= SW_RENDERING_MAX_HEIGHT) {
      return SW_RENDERING_MAX_HEIGHT;
    }
    if (width >= SW_RENDERING_MAX_WIDTH) {
      return height / width * SW_RENDERING_MAX_WIDTH;
    }
  }

  return height;
}
