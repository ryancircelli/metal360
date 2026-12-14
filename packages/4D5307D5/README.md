<!-- SPDX-License-Identifier: 0BSD -->
# Gears of War

Pure-TOML Metal360 package (zero C++ hooks, zero codegen overrides).

```sh
PYTHONPATH=src python3 -m metal360 build /path/to/gears-disc-or-folder --package packages/gears --out ./out/gears.app
```

For `.m360` single-file packing (macOS & iOS):

```sh
PYTHONPATH=src python3 -m metal360 pack-m360 --iso /path/to/gears.iso -o gears.m360
```

The package accepts only the retail disc executable fingerprint listed in `metal360-package.toml`. No per-game runtime tuning or native hooks are required.
