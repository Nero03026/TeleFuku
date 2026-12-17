# 第三方軟體授權聲明

TeleFuku 的安裝檔（`.dmg`／`.pkg`）以靜態連結方式內含下列第三方軟體。這些軟體依其各自的授權條款散布，其著作權歸原作者所有。

| 元件 | 版本 | 授權 | 原始碼 |
|---|---|---|---|
| FreeRDP（含 WinPR） | 3.34.2 | Apache License 2.0 | https://github.com/FreeRDP/FreeRDP |
| OpenSSL | 3.5.10 | Apache License 2.0 | https://github.com/openssl/openssl |

TeleFuku 本身採用 MIT 授權（見 [`LICENSE`](LICENSE)）；上述兩者則依 Apache License 2.0 散布，完整條款請參閱 [`ThirdPartyLicenses/Apache-2.0.txt`](ThirdPartyLicenses/Apache-2.0.txt)，或 https://www.apache.org/licenses/LICENSE-2.0 。

## FreeRDP

Copyright FreeRDP contributors.
Licensed under the Apache License, Version 2.0.

TeleFuku 使用 `Scripts/build-freerdp-static.sh` 從官方原始碼編譯 FreeRDP，未修改其原始碼，僅透過 CMake 選項停用部分功能（X11、FFmpeg、Kerberos 等）。

## OpenSSL

Copyright (c) 1998-2025 The OpenSSL Project Authors.
Licensed under the Apache License, Version 2.0.

TeleFuku 使用 `Scripts/build-freerdp-static.sh` 從官方原始碼編譯 OpenSSL（`no-shared no-module`），未修改其原始碼。

## 系統程式庫

TeleFuku 另外動態連結 macOS 內建的系統程式庫（例如 `libz`、`libc++`）。這些程式庫由作業系統提供，並未包含在 TeleFuku 的安裝檔中。
