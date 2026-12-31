# media_kit_video 2.0.1, changed for Keepnear

Taken from pub.dev (MIT, see LICENSE), without `example/`. Only
`windows/video_output.cc` and `windows/video_output.h` are changed:

- A new texture was announced (`texture_id_`) before it was put into the map
  Flutter's raster thread looks it up in: `map::at` threw and the whole app
  ended (0xC0000409 in flutter_windows.dll; media-kit issue #1484). Now each
  texture is one object that is complete before it is used, and "no picture
  right now" leaves out one frame.
- The surface was made anew while the raster thread could still be reading it.
- The size of the video was read from memory never written to when the video
  had just stopped.
- Closing could wait for ever when it came while the size was changing.

When taking a newer version: look whether these are fixed there; then this
folder and `dependency_overrides` in `apps/desktop/pubspec.yaml` can go.
