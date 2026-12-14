# SPDX-License-Identifier: 0BSD
# Runs once per binary: bo2 (default.xex: front end, Multiplayer) and bo2mp (default_mp.xex: Zombies).
target_sources(${METAL360_GAME_TARGET} PRIVATE src/register.cpp src/field_of_view.cpp)
if(METAL360_GAME_TARGET STREQUAL "bo2mp")
  target_sources(${METAL360_GAME_TARGET} PRIVATE src/zombies_mods.cpp)
  target_compile_definitions(${METAL360_GAME_TARGET} PRIVATE BO2_ZOMBIES=1)
  target_link_libraries(${METAL360_GAME_TARGET} PRIVATE rex::ui)  # the Restart Zombies row on the Guide's Mods page
endif()
