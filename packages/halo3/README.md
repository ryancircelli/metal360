<!-- SPDX-License-Identifier: 0BSD -->
# Halo 3

Pure-TOML Metal360 package (zero C++ hooks) with 4 companion audio DLL modules.

```sh
PYTHONPATH=src python3 -m metal360 build /path/to/halo3-disc-or-folder --package packages/halo3 --out ./out/halo3.app
```

For `.m360` single-file packing (macOS & iOS):

```sh
PYTHONPATH=src python3 -m metal360 pack-m360 --iso /path/to/halo3.iso -o halo3.m360
```

The package verifies the retail main executable and four companion audio DLL fingerprints (`WaveShell-Xbox.dll`, `WavesLibDLL.dll`, `waves/L360.dll`, `waves/Q10.dll`). Keep the `waves/` subdirectory and original guest module paths. The DLLs are compiled as companion modules loaded into the game process rather than separate launch binaries.

The XAPI fiber entrypoint bindings in `overrides.toml` bind to the SDK's shared implementations; deriving those entrypoints automatically remains shared scanner debt.
