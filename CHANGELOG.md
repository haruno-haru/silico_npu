# Changelog

All notable changes to `silico_npu` are documented in this file.

## [0.1.0] - 2026-12-16

### Added
- Single unified zero-dependency Hex package (`silico_npu`) supporting Erlang (`rebar3`), Elixir (`mix`), and Gleam (`gleam`) from one repository root.
- Strictly read-only, non-intrusive live NPU discovery via optional C11 NIF (`c_src/silico_npu_nif.c`) and zero-dependency pure-Erlang OS probes (`sysfs` on Linux, isolated `ioreg` text parser on macOS).
- Multi-NPU discovery across macOS (Apple Neural Engine `H11ANEIn` + `pmgr` DVFS clock range, USB NPUs such as Google Coral / Intel Movidius, PCIe NPU allowlist) and Linux (`/sys/class/accel` mainline DRM accelerators, `/sys/class/hailo_chardev`, `/sys/class/apex`, Arm China Zhouyi `armchina`/`aipu` + `devfreq`, Qualcomm `cdsp` `remoteproc`/`fastrpc`, and explicit-allowlist PCIe/USB discovery).
- Strict audio/sensor/modem DSP, video codec, ISP, GPU, and non-NPU crypto exclusion; two-phase canonical physical path deduplication; integer PCIe MT/s and USB bps link speeds; read-only `/dev/*` permission checks via `lstat` + `access(R_OK | W_OK)`.
- Open namespaced `"npu.*"` `capabilities/0,1` projection composable with `silico_cpu`, human-readable `format_devices/0,1`, JSON-encodable maps/structs (`Jason.Encoder`, Elixir `JSON.Encoder`, OTP `json:encode/1`), and pure-Erlang prebuilt NIF fetcher (`scripts/fetch_nif.erl`).
