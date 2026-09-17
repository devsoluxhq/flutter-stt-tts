// Linux-only integration with libasound's null PCM plugin. This validates ALSA
// call/state sequencing without claiming microphone/speaker hardware coverage.
#include "../../linux/alsa_backend.h"
#include <cassert>
#include <cstdlib>
#include <iostream>

int main() {
  assert(std::getenv("ALSA_CONFIG_PATH") != nullptr);
  stt_tts_device::AlsaBackend device;
  device.Open();
  device.StartCapture();
  std::array<int16_t, 512> captured{};
  const auto count = device.ReadCapture(captured.data(), captured.size());
  assert(count == captured.size());
  const auto tail = device.FinishCapture();
  assert(tail.size() <= 2048);
  std::cout << "PASS actual ALSA null-device mono capture setup/read/stop\n";
  for (const int rate : {8000, 16000, 22050, 48000, 192000}) {
    device.BeginPlayback(stt_tts_device::ToPcm16({0.1f, -0.1f}, rate), rate);
    bool consumed = false;
    for (int iteration = 0; iteration < 100 && !consumed; ++iteration) {
      consumed = device.PumpPlayback();
      if (!consumed) std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    assert(consumed);
  }
  std::cout << "PASS actual ALSA requested-rate configuration and drain at five rates\n";
  device.BeginPlayback(stt_tts_device::ToPcm16({0.1f, -0.1f}, 22050), 22050);
  device.FlushPlayback();
  assert(device.Close());
  device.Open();
  assert(device.Close());
  std::cout << "PASS actual ALSA flush/close/reopen; null PCM only, no hardware\n";
}
