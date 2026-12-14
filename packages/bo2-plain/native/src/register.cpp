// SPDX-License-Identifier: 0BSD
// Black Ops II (plain): package entry. The Zombies binary adds its mod rows to the Guide's Mods page.
#include <metal360/package_api.h>

void RegisterFieldOfView();

#ifdef BO2_ZOMBIES
void RegisterZombiesMods();
#endif

void metal360::RegisterPackage(rex::GameApi&) {
  RegisterFieldOfView();
#ifdef BO2_ZOMBIES
  RegisterZombiesMods();
#endif
}
