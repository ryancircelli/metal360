<!-- SPDX-License-Identifier: 0BSD -->
# Assassin's Creed

Pure-TOML Metal360 package (zero C++ hooks, zero codegen overrides).

```sh
PYTHONPATH=src python3 -m metal360 build /path/to/ac1-disc-or-folder --package packages/ac1 --out ./out/ac1.app
```

For `.m360` single-file packing (macOS & iOS):

```sh
PYTHONPATH=src python3 -m metal360 pack-m360 --iso /path/to/ac1.iso -o ac1.m360
```

The package accepts only the retail disc executable fingerprint listed in `metal360-package.toml`. No per-game runtime tuning or native hooks are required.
