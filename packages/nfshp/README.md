<!-- SPDX-License-Identifier: 0BSD -->
# Need for Speed: Hot Pursuit (2010)

Pure-TOML Metal360 package (zero C++ hooks) with companion DLL module `Alaska.xex.DLL`.

```sh
PYTHONPATH=src python3 -m metal360 build /path/to/nfshp-disc-or-folder --package packages/nfshp --out ./out/nfshp.app
```

For `.m360` single-file packing (macOS & iOS):

```sh
PYTHONPATH=src python3 -m metal360 pack-m360 --iso /path/to/nfshp.iso -o nfshp.m360
```

The package verifies both the retail disc launcher executable (`default.xex`) and the companion module (`Alaska.xex.DLL`). Both are required; no per-game runtime tuning or native hooks are needed.
