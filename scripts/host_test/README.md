# Host validation of the native decoder

`bridge_harness.cpp` exercises the exact C++ core the iOS app links
(`native/cfc_bridge.cpp` + libcimbar + OpenCV + zstd + wirehair) on a desktop:

1. Takes PNG frames produced by the wasm encoder (`web/` — e.g. rendered with
   `Module._cimbare_render()` / `Module._cimbare_next_frame(false)`).
2. Feeds them as BGRA buffers to `cfc_process_bgra(..., mode=0)` (autodetect).
3. Expects the completed file in the output directory to match the payload.

Tested on Linux with `libopencv-dev` 4.6: 22 frames (1040×1040, mode B,
payload 20 000 random bytes) → detected mode 68 → `cfc_payload.bin` written,
byte-for-byte match.

Build:

```bash
cmake -S native -B /tmp/cfc-linux -DCMAKE_BUILD_TYPE=MinSizeRel -DOPENCV_HEADERS=/usr/include/opencv4
cmake --build /tmp/cfc-linux --parallel
g++ -std=c++17 -O1 scripts/host_test/bridge_harness.cpp -Inative \
  /tmp/cfc-linux/libcfc_bridge.a \
  /tmp/cfc-linux/src/lib/cimb_translator/libcimb_translator.a \
  /tmp/cfc-linux/src/lib/extractor/libextractor.a \
  /tmp/cfc-linux/src/third_party_lib/libcorrect/lib/libcorrect.a \
  /tmp/cfc-linux/src/third_party_lib/wirehair/libwirehair.a \
  /tmp/cfc-linux/src/third_party_lib/zstd/libzstd.a \
  $(pkg-config --cflags --libs opencv4) -lpthread -o /tmp/harness
```
