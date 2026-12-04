# CZstd (vendored zstd 1.5.7 decoder)

- **Upstream:** `facebook/zstd`, tag `v1.5.7` (`f8745da6`)
- **Command:** `sh build/single_file_libs/create_single_file_decoder.sh`
- **SHA-256:**
  - `zstddeclib.c`: `5eb38abe0a7eea13674b312a006df72002d4192f0f0b4d09e6f03fb927a1f3d0` (22,241 lines)
  - `include/zstd.h`: `9b4bc8245565c98ccfc61c07749928b57e7c0f6fddb0530c4f6aa1971893d88b`
  - `include/zstd_errors.h`: `66a8c3f71d12ea6e797e4f622f31f3f8f81c41b36f48cad4f5de7d8bfb6aac0a`
  - `LICENSE`: `7055266497633c9025b777c78eb7235af13922117480ed5c674677adc381c9d8`

Note: The single-file decoder amalgamation sets `ZSTD_STRIP_ERROR_STRINGS` (`zstddeclib-in.c:44`), so Swift callers log the numeric error code (`ZSTD_getErrorCode(result).rawValue`).
