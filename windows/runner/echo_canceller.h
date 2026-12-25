#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <mutex>
#include <vector>

/// Lightweight real-time Normalized LMS (NLMS) acoustic echo canceller for
/// 16 kHz mono Int16 audio on Windows (WASAPI loopback reference -> mic capture).
///
/// Design goals:
/// - Header-only, zero external dependencies, deterministic and unit-testable.
/// - Cancels correlated speaker loopback (e.g. YouTube/music) from the mic signal.
/// - Includes energy-ratio double-talk freeze so near-end speech is preserved.
class EchoCanceller {
 public:
  explicit EchoCanceller(size_t filter_taps = 256, double step_size = 0.25)
      : taps_(filter_taps),
        mu_(step_size),
        weights_(filter_taps, 0.0),
        x_hist_(filter_taps, 0.0),
        ref_ring_(16000, 0.0) {}

  void Reset() {
    std::lock_guard<std::mutex> lock(mutex_);
    std::fill(weights_.begin(), weights_.end(), 0.0);
    std::fill(x_hist_.begin(), x_hist_.end(), 0.0);
    std::fill(ref_ring_.begin(), ref_ring_.end(), 0.0);
    ref_read_ = 0;
    ref_write_ = 0;
    ref_available_ = 0;
    x_pos_ = 0;
  }

  /// Push speaker loopback reference samples (16 kHz mono Int16).
  void PushReference(const int16_t* samples, size_t count) {
    if (!samples || count == 0) return;
    std::lock_guard<std::mutex> lock(mutex_);
    const size_t cap = ref_ring_.size();
    for (size_t i = 0; i < count; ++i) {
      ref_ring_[ref_write_] = static_cast<double>(samples[i]) / 32768.0;
      ref_write_ = (ref_write_ + 1) % cap;
      if (ref_available_ < cap) {
        ++ref_available_;
      } else {
        ref_read_ = (ref_read_ + 1) % cap;
      }
    }
  }

  /// Subtract correlated speaker echo from microphone capture samples in-place
  /// or into [out_samples] (16 kHz mono Int16).
  void ProcessCapture(const int16_t* in_samples, int16_t* out_samples,
                      size_t count) {
    if (!in_samples || !out_samples || count == 0) return;
    std::lock_guard<std::mutex> lock(mutex_);
    const size_t cap = ref_ring_.size();

    // If no reference audio has arrived, pass microphone through untouched.
    if (ref_available_ == 0) {
      if (in_samples != out_samples) {
        std::copy(in_samples, in_samples + count, out_samples);
      }
      return;
    }

    // Keep latency tight: if loopback drifted ahead by > 60 ms (960 samples),
    // skip stale reference frames so mic and loopback stay aligned.
    constexpr size_t kMaxLagSamples = 960;
    if (ref_available_ > count + kMaxLagSamples) {
      const size_t drop = ref_available_ - (count + kMaxLagSamples / 2);
      ref_read_ = (ref_read_ + drop) % cap;
      ref_available_ -= drop;
    }

    constexpr double kEps = 1e-4;
    for (size_t i = 0; i < count; ++i) {
      double ref = 0.0;
      if (ref_available_ > 0) {
        ref = ref_ring_[ref_read_];
        ref_read_ = (ref_read_ + 1) % cap;
        --ref_available_;
      }

      x_hist_[x_pos_] = ref;
      double y = 0.0;
      double norm = kEps;
      size_t idx = x_pos_;
      for (size_t k = 0; k < taps_; ++k) {
        const double xk = x_hist_[idx];
        y += weights_[k] * xk;
        norm += xk * xk;
        idx = (idx == 0) ? (taps_ - 1) : (idx - 1);
      }

      const double d = static_cast<double>(in_samples[i]) / 32768.0;
      const double e = d - y;

      // Double-talk detector: only adapt when reference has energy and error
      // is not overwhelmingly larger than reference (near-end voice burst).
      const double ref_energy = norm - kEps;
      if (ref_energy > 1e-5 && (e * e) < 4.0 * ref_energy + 1e-3) {
        const double gain = (mu_ * e) / norm;
        size_t uidx = x_pos_;
        for (size_t k = 0; k < taps_; ++k) {
          weights_[k] += gain * x_hist_[uidx];
          uidx = (uidx == 0) ? (taps_ - 1) : (uidx - 1);
        }
      }

      x_pos_ = (x_pos_ + 1) % taps_;
      const double clamped = std::clamp(e, -1.0, 1.0);
      out_samples[i] = static_cast<int16_t>(std::lround(clamped * 32767.0));
    }
  }

 private:
  size_t taps_;
  double mu_;
  std::vector<double> weights_;
  std::vector<double> x_hist_;
  std::vector<double> ref_ring_;
  size_t ref_read_ = 0;
  size_t ref_write_ = 0;
  size_t ref_available_ = 0;
  size_t x_pos_ = 0;
  std::mutex mutex_;
};
