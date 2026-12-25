#include "../windows/runner/hud_placement.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <cassert>
#include <iostream>
#include <limits>

bool near(double a, double b) { return std::abs(a - b) < .000001; }
int main() {
  assert(HudBacklogCount(false, 0, true) == 0); // One transcription, no backlog.
  assert(HudBacklogCount(false, 1, false) == 0); // Worker has not taken the first job yet.
  assert(HudBacklogCount(true, 0, false) == 0); // First recording.
  assert(HudBacklogCount(true, 0, true) == 1); // Second recording.
  assert(HudBacklogCount(true, 1, true) == 2); // Third recording.
  assert(HudBacklogCount(false, 1, true) == 1);
  assert(HudBacklogCount(false, 9, true) == 9); // Ten unfinished dictations.
  const int64_t channel_pending = static_cast<int64_t>(std::numeric_limits<int>::max()) + 1;
  assert(HudBacklogCount(false, channel_pending, true) == channel_pending);
  assert(HudPanelWidth(HudBacklogCount(false, 0, true) > 0, false) == 372);
  assert(HudPanelWidth(HudBacklogCount(true, 0, true) > 0, false) == 420);
  assert(HudPanelWidth(false, false) == 372);
  assert(HudPanelWidth(true, false) == 420);
  assert(HudPanelWidth(false, true) == 420);
  assert(HudPanelWidth(true, true) == 420);
  HudPlacement layout;
  const HudArea work{-1920, -200, 1920, 1080};
  auto point = layout.Origin(work, 372, 52);
  assert(near(point.x, -1146) && near(point.y, 736));
  point = layout.Snap({-1140, 309}, work, 372, 52);
  assert(near(point.x, -1146) && near(point.y, 314));
  point = layout.Snap({-1120, 285}, work, 372, 52);
  assert(near(point.x, -1120) && near(point.y, 285));
  point = layout.Clamp({-5000, 5000}, work, 372, 52);
  assert(near(point.x, work.left) && near(point.y, 828));
  point = layout.Clamp({9999, 9999}, {20, 30, 100, 20}, 372, 52);
  assert(near(point.x, 20) && near(point.y, 30));
  layout.Capture({-1146, 314}, work, 372, 52);
  assert(layout.positioned && near(layout.x, .5) && near(layout.y, .5));
  point = layout.Origin({100, 50, 2560, 1440}, 744, 104);
  assert(near(point.x + 372, 1380) && near(point.y + 52, 770));
  point = layout.Snap({1024, 700}, {100, 50, 2560, 1440}, 744, 104, 24);
  assert(near(point.x, 1008) && near(point.y, 718));
  point = layout.Snap({1036, 686}, {100, 50, 2560, 1440}, 744, 104, 24);
  assert(near(point.x, 1036) && near(point.y, 686));
  assert(near(HudPlacement::ValidScale(.1), .8));
  assert(near(HudPlacement::ValidScale(20), 1.6));
  assert(near(HudPlacement::ValidScale(std::numeric_limits<double>::quiet_NaN()), 1));
  assert(near(HudPlacement::ValidScale(std::numeric_limits<double>::infinity()), 1));
  for (int i = 0; i <= 100; i++) {
    auto p = layout.Clamp({work.left + i * 19.2, work.top + i * 10.8}, work, 372, 52);
    layout.Capture(p, work, 372, 52);
    auto restored = layout.Origin(work, 372, 52);
    assert(near(restored.x, p.x) && near(restored.y, p.y));
  }
  for (double dpi : {1.0, 1.5, 2.0}) {
    HudArea display{-1920 * dpi, -200 * dpi, 1920 * dpi, 1080 * dpi};
    for (int corner = 0; corner < 4; ++corner) {
      auto collision = HudControlsPlacement::Rect(display, 360 * dpi, 228 * dpi, corner, dpi);
      int next = HudControlsPlacement::Corner(display, 360 * dpi, 228 * dpi, collision, corner, dpi);
      assert(next != corner);
      assert(!HudControlsPlacement::Overlaps(HudControlsPlacement::Rect(display, 360 * dpi, 228 * dpi, next, dpi), collision, 32 * dpi));
      assert(HudControlsPlacement::Corner(display, 360 * dpi, 228 * dpi, collision, next, dpi) == next);
    }
  }
  assert(HudControlsPlacement::Corner(work, 360, 228, {}, 2) == 2);
  const auto before = layout;
  auto draft = layout;
  draft.Capture({-1500, 500}, work, 372, 52);
  draft.scale = 1.4;
  draft = before;  // Cancel restores both coordinates and scale.
  assert(draft.x == before.x && draft.y == before.y && draft.scale == before.scale);
  draft = HudPlacement(); // Reset restores default alignment and scale.
  assert(!draft.positioned && draft.scale == 1);

  // Corner-pinning regression tests: all 4 corners must stay flush across
  // recording (372x52), queue (420x52), streaming overlay (440x148), and timer (92x34).
  struct CornerCase { double x, y; bool right, bottom; };
  const CornerCase corners[] = {
    {1.0, 1.0, true, true},   // bottom-right
    {0.0, 1.0, false, true},  // bottom-left
    {1.0, 0.0, true, false},  // top-right
    {0.0, 0.0, false, false}, // top-left
  };
  const double sizes[][2] = {{420, 52}, {372, 52}, {440, 148}, {92, 34}, {372, 52}};
  for (const auto& c : corners) {
    HudPlacement p;
    p.positioned = true;
    p.x = c.x;
    p.y = c.y;
    for (const auto& s : sizes) {
      auto o = p.Origin(work, s[0], s[1]);
      const double expected_x = c.right ? (work.left + work.width - s[0]) : work.left;
      const double expected_y = c.bottom ? (work.top + work.height - s[1]) : work.top;
      assert(near(o.x, expected_x) && near(o.y, expected_y));
    }
  }
  std::cout << "Windows HUD geometry: all checks passed\n";
}
