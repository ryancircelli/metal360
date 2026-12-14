<!-- SPDX-License-Identifier: 0BSD -->
# Need for Speed: Most Wanted (2012)

Pure-TOML Metal360 package (zero C++ hooks) with companion DLL module `HAWAII.XEX.DLL`.

```sh
PYTHONPATH=src python3 -m metal360 build /path/to/nfsmw2012-disc-or-folder --package packages/nfsmw2012 --out ./out/nfsmw2012.app
```

For `.m360` single-file packing (macOS & iOS):

```sh
PYTHONPATH=src python3 -m metal360 pack-m360 --iso /path/to/nfsmw2012.iso -o nfsmw2012.m360
```

The package verifies both the retail disc launcher executable (`default.xex`) and the companion module (`HAWAII.XEX.DLL`). Both are required; no per-game runtime tuning or native hooks are needed.
