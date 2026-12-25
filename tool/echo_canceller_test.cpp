#include "../windows/runner/echo_canceller.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <cassert>
#include <cmath>
#include <iostream>
#include <vector>

namespace {

double Rms(const std::vector<int16_t>& buf, size_t start, size_t end) {
  double sum = 0.0;
  for (size_t i = start; i < end; ++i) {
    const double s = static_cast<double>(buf[i]) / 32768.0;
    sum += s * s;
  }
  return std::sqrt(sum / static_cast<double>(end - start));
}

}  // namespace

int main() {
  EchoCanceller aec(128, 0.35);

  // 1. Pure system audio echo (delayed by 12 samples, attenuated 0.6x) must be
  //    strongly attenuated once the NLMS filter converges.
  constexpr size_t kTotal = 16000;  // 1 second at 16 kHz
  std::vector<int16_t> ref(kTotal);
  std::vector<int16_t> mic(kTotal);
  std::vector<int16_t> out(kTotal);

  uint32_t rng = 0x12345678;
  auto next_rand = [&]() -> double {
    rng = rng * 1664525u + 1013904223u;
    return (static_cast<double>(rng & 0xFFFF) / 32768.0) - 1.0;
  };

  for (size_t i = 0; i < kTotal; ++i) {
    ref[i] = static_cast<int16_t>(next_rand() * 14000.0);
  }
  for (size_t i = 0; i < kTotal; ++i) {
    const double echo =
        (i >= 12 ? 0.55 * ref[i - 12] : 0.0) +
        (i >= 24 ? -0.20 * ref[i - 24] : 0.0);
    mic[i] = static_cast<int16_t>(std::clamp(echo, -32767.0, 32767.0));
  }

  constexpr size_t kBlock = 320;  // 20 ms blocks
  for (size_t pos = 0; pos < kTotal; pos += kBlock) {
    const size_t n = std::min(kBlock, kTotal - pos);
    aec.PushReference(ref.data() + pos, n);
    aec.ProcessCapture(mic.data() + pos, out.data() + pos, n);
  }

  const double mic_rms = Rms(mic, kTotal / 2, kTotal);
  const double out_rms = Rms(out, kTotal / 2, kTotal);
  const double attenuation_db = 20.0 * std::log10(mic_rms / std::max(out_rms, 1e-9));
  assert(attenuation_db > 15.0);

  // 2. Near-end speech + echo: near-end voice (300 Hz tone) must survive cleanly.
  std::vector<int16_t> near_end(kTotal);
  std::vector<int16_t> mixed(kTotal);
  std::vector<int16_t> cleaned(kTotal);
  for (size_t i = 0; i < kTotal; ++i) {
    const double voice =
        std::sin(2.0 * 3.141592653589793 * 300.0 * static_cast<double>(i) / 16000.0) *
        8000.0;
    near_end[i] = static_cast<int16_t>(voice);
    const double echo =
        (i >= 12 ? 0.55 * ref[i - 12] : 0.0) +
        (i >= 24 ? -0.20 * ref[i - 24] : 0.0);
    mixed[i] = static_cast<int16_t>(std::clamp(voice + echo, -32767.0, 32767.0));
  }
  for (size_t pos = 0; pos < kTotal; pos += kBlock) {
    const size_t n = std::min(kBlock, kTotal - pos);
    aec.PushReference(ref.data() + pos, n);
    aec.ProcessCapture(mixed.data() + pos, cleaned.data() + pos, n);
  }
  const double voice_rms = Rms(near_end, kTotal / 2, kTotal);
  const double cleaned_rms = Rms(cleaned, kTotal / 2, kTotal);
  assert(cleaned_rms > voice_rms * 0.65 && cleaned_rms < voice_rms * 1.35);

  std::cout << "Windows EchoCanceller (NLMS): all checks passed (attenuation="
            << attenuation_db << " dB)\n";
  return 0;
}
