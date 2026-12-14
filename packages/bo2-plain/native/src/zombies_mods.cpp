// SPDX-License-Identifier: 0BSD
//
// Black Ops II Zombies (default_mp.xex, module hash 5699D5C3866AD7DF): script mods (package debt, see metal360-package.toml).
//
// Asset replacement, dumping (REX_MOD_ASSET_DUMP / BO2_SCRIPT_DUMP), and deferred relaunch
// (rex_guest_check_relaunch at 0x824032D8) live in core rexglue-sdk. This file only wires BO2's
// compiled-script asset lookup (sub_822CAE50, type 50) and the stock _zm.gsc bot-count patch.

#include "bo2mp_init.h"  // the generated function declarations

#include <cstdint>
#include <cstring>
#include <filesystem>
#include <vector>

#include <rex/console_command.h>
#include <rex/kernel/mods.h>
#include <rex/launch_request.h>
#include <rex/logging/log_category.h>
#include <rex/ppc/hook.h>
#include <rex/settings_registry.h>
#include <rex/ui/guide.h>

REX_EXTERN(__imp__sub_822CAE50);

namespace {
constexpr uint32_t kScriptAssetType = 50;

struct BotsSettings final : rex::SettingOwner {
  BotsSettings() : SettingOwner("bo2") {}
  REX_SETTING(rex::i32, bot_count, 1, "Bot count for the next solo Zombies match", rex::Range{1, 3});
};

BotsSettings& BotSettings() {
  static BotsSettings settings;
  return settings;
}

uint32_t Load32(const uint8_t* base, uint32_t addr) {
  uint32_t v;
  std::memcpy(&v, base + addr, 4);
  return __builtin_bswap32(v);
}

void Store32(uint8_t* base, uint32_t addr, uint32_t value) {
  value = __builtin_bswap32(value);
  std::memcpy(base + addr, &value, 4);
}

void SetStockBotSpawnCount(uint8_t* script, uint32_t size) {
  const int count = BotSettings().bot_count.Get();
  if (count == 1) return;
  const auto mod = REX_SETTINGS().Find("runtime.mod");
  if (!mod || (*mod)->GetText() != "Bots") return;
  std::error_code error;
  if (std::filesystem::exists(rex::mods::Root() / "Bots", error) || error) return;

  // Retail Town _zm.gsc: retarget its local zbot_spawn() import to the bundled _zm_bot wrapper.
  constexpr uint32_t kTownScriptSize = 105301;
  constexpr uint32_t kStockChecksum = 0x13374506;
  constexpr uint32_t kSpawnImport = 0x136E1;
  constexpr uint32_t kLocalSpawn = 0x73068438;
  constexpr uint32_t kCallSite = 0x928E;
  constexpr uint32_t kBotsNamespace = 0x7D05;
  constexpr uint32_t kTwoBotsName = 0x759E;    // add_bots
  constexpr uint32_t kThreeBotsName = 0x7306;  // zbot_spawn
  if (size != kTownScriptSize || Load32(script, 8) != kStockChecksum ||
      Load32(script, kSpawnImport) != kLocalSpawn ||
      Load32(script, kSpawnImport + 8) != kCallSite) {
    return;
  }
  const uint32_t wrapper = count == 2 ? kTwoBotsName : kThreeBotsName;
  Store32(script, kSpawnImport, (wrapper << 16) | kBotsNamespace);
  REXLOG_INFO("[bots] Town spawn count {}", count);
}

struct Bo2Commands final : rex::SettingOwner {
  Bo2Commands() : SettingOwner("bo2") {}
  REX_COMMAND(restart_zombies, "Start Zombies again (back to its menu) so the next match loads the mod that is on",
              [](std::string_view) -> rex::Result<void> {
                rex::QueueRelaunch();
                return {};
              });
};
}  // namespace

REX_HOOK_RAW(sub_822CAE50) {
  const uint32_t type = ctx.r3.u32;
  __imp__sub_822CAE50(ctx, base);
  const uint32_t header = ctx.r3.u32;
  if (type != kScriptAssetType || !header) return;

  const auto asset = rex::mods::TryReplaceGuestAsset(base, header, {0, 4, 8}, "BO2_SCRIPT_DUMP");
  if (!asset.replaced && asset.relative && asset.data_addr &&
      std::strcmp(asset.relative, "maps/mp/zombies/_zm.gsc") == 0) {
    SetStockBotSpawnCount(base + asset.data_addr, asset.size);
  }
}

void RegisterZombiesMods() {
  static Bo2Commands commands;
  (void)REX_SETTINGS().Register(commands);
  (void)REX_SETTINGS().Register(BotSettings());
  rex::ui::guide::RegisterListProvider("mods", [] {
    return std::vector<rex::ui::guide::Item>{
        rex::ui::guide::CvarChoice("bo2.bot_count", {"1", "2", "3"}, {}, "Bot Count",
                                   "For the bundled Bots mod in solo Town Survival. Restart Zombies to apply."),
        rex::ui::guide::Action(
            "Restart Zombies",
            [] {
              rex::QueueRelaunch();
              rex::ui::guide::LogChange("Restart Zombies", "queued");
            },
            "Starts Zombies again, back to its menu; the next match loads the mod that is on. Close the Guide to let it run.")};
  });
}
