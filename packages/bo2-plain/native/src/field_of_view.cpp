// SPDX-License-Identifier: 0BSD

#include <array>
#include <cstdint>

#include <rex/ppc/context.h>
#include <rex/settings_registry.h>

namespace {

class FieldOfViewSettings final : public rex::SettingOwner {
 public:
  FieldOfViewSettings() : SettingOwner("bo2") {}

  REX_SETTING(uint32_t, fov_player_1, 0, "Player 1 field of view in Zombies (0 uses Shared)");
  REX_SETTING(uint32_t, fov_player_2, 0, "Player 2 field of view in Zombies (0 uses Shared)");
  REX_SETTING(uint32_t, fov_player_3, 0, "Player 3 field of view in Zombies (0 uses Shared)");
  REX_SETTING(uint32_t, fov_player_4, 0, "Player 4 field of view in Zombies (0 uses Shared)");
};

FieldOfViewSettings settings;
const std::array player_fields{&settings.fov_player_1, &settings.fov_player_2, &settings.fov_player_3,
                               &settings.fov_player_4};

}  // namespace

void RegisterFieldOfView() {
  (void)REX_SETTINGS().Register(settings);
}

void Bo2LocalFieldOfView(PPCRegister& local_player, PPCRegister& degrees) {
  const auto player = local_player.u32;
  if (player < player_fields.size()) {
    const auto value = player_fields[player]->Get();
    if (value >= 55 && value <= 110) {
      degrees.f64 = value;
    }
  }
}
