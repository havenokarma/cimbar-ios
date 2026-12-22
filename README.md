# Cimbar iOS — CameraFileCopy (sz3/cfc) для iPhone

Полноценное нативное iOS-приложение (Swift + AVFoundation + libcimbar/OpenCV C++ +
WKWebView-энкодер), повторяющее Android-приложение
[CameraFileCopy (sz3/cfc) v0.6.8](https://github.com/sz3/cfc).

Исходник Android-приложения / APK: см. `../cfc-port` (скачан `cfc_arm64_0.6.8.apk`,
sha256 `e91d5138…c4593`).

## Как устроено (мэппинг Android → iOS)

| Android (cfc v0.6.8) | iOS (этот репозиторий) |
|---|---|
| `MainActivity` + OpenCV `CameraBridgeViewBase` | `DecoderViewController`: `AVCaptureSession` (BGRA 1920×1080, 15 fps) |
| `jni.cpp` / `libcfc-cpp.so` (JNI вокруг `MultiThreadedDecoder`) | `native/cfc_bridge.cpp` + `MultiThreadedDecoder.h` + libcimbar/OpenCV, статически вшиты в приложение |
| `drawGuidance` / `drawProgress` (рисует OpenCV в кадр) | `GuidanceView` / `ProgressBarsView` (CoreGraphics-оверлей, те же формулы) |
| `ModeSelToggle` (Auto ↔ определённый режим) | кнопка `Mode: Auto (B)` в правом верхнем углу |
| `ACTION_CREATE_DOCUMENT` (сохранение файла) | `UIDocumentPickerViewController(forExporting:)` (Файлы) |
| `WebViewActivity` + `assets/index.html` + `cimbar_js.wasm` | `EncoderViewController`: `WKWebView` + встроенныйwasm, раздаётся локальным HTTP-сервером `127.0.0.1` из бандла |
| свайп вверх → энкодер | свайп вверх (или кнопка Send) → энкодер; свайп вниз/✕ → назад |
| `FLAG_KEEP_SCREEN_ON` | `UIApplication.shared.isIdleTimerDisabled = true` |

## Сборка (GitHub Actions, macOS runner)

Workflow `.github/workflows/ios.yml` на `macos-15`:
1. качает `opencv-4.12.0-ios-framework.zip`;
2. собирает libcimbar + `cfc_bridge` под iOS arm64 через CMake (`scripts/build-native.sh`),
   сливает архивы в `libcfc_all.a` (`libtool -static`);
3. генерирует Xcode-проект (`xcodegen`);
4. `xcodebuild archive` без подписи (`CODE_SIGNING_ALLOWED=NO`);
5. пакует **unsigned IPA** в артефакт `Cimbar-unsigned-ipa`.

Локальная сборка на Mac — те же шаги (см. workflow).

## Готовый артефакт

- Actions: https://github.com/havenokarma/cimbar-ios/actions
- Релиз: https://github.com/havenokarma/cimbar-ios/releases/latest
  (файл `Cimbar-unsigned.ipa`, arm64, 3.7 МБ, iOS 15.0+)

## Установка на iPhone

Артефакт — неподписанный IPA (`Cimbar-unsigned.ipa`). Подписать своим Apple ID можно:

- **Sideloadly** (Windows/macOS) или **AltStore** — бесплатный Apple ID, 7 дней,
  переустановка автоматическая (AltStore);
- **TrollStore** (iOS 14–17.x с уязвимостью) — подпись не нужна;
- платный Apple Developer — подписать `xcodebuild` с `DEVELOPMENT_TEAM` и установить
  через `ios-deploy`/TestFlight.

Bundle ID: `org.cimbar.camerafilecopy`, версия `0.6.8`, минимум iOS 15.0, arm64.

## Проверка после установки

1. Receive: навести камеру на `https://cimbar.org` (или экран Send этого же приложения
   на другом телефоне). Уголки: белые → жёлтые (кадр найден) → зелёные (кадр декодирован).
   Внизу полосы прогресса. По завершении — системный выбор места сохранения (Файлы).
2. Send: свайп вверх / Send → ☰ → Find File → выбрать файл. На экране — анимированный
   cimbar (wasm-энкодер из libcimbar). Свайп вниз / ✕ → назад к камере.

## Что проверено

- GitHub Actions `macos-15`: сборка libcimbar/OpenCV под arm64 + `xcodebuild archive`
  + упаковка IPA — успешно (2 мин 18 с).
- IPA: Mach-O arm64, символы `MultiThreadedDecoder`, `CimbReader`, `Scanner`, OpenCV;
  в бандле `web/` (wasm-энкодер) и иконка из APK; `MinimumOSVersion = 15.0`.
- Нативный декодер (те же исходники `cfc_bridge.cpp` + libcimbar) прогнан на Linux:
  22 кадра от wasm-энкодера → автодетект режима `68 (B)` → файл 20 000 байт совпал
  с исходным байт-в-байт (см. `scripts/host_test/`).
