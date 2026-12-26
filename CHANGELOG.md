# Changelog

All notable changes to `silico_npu` are documented in this file.

## [0.1.4] - 2026-12-26

### Added
- Zero-wake Linux Google Tensor SoC Edge TPU sysfs probing across both the C11 NIF and `pure_erlang` backend with normalized vendor/family metadata and fixture test coverage.

### Fixed
- Use the `H11ANEIn` IORegistry entry name on macOS when the parent node lacks an explicit `name` property.

## [0.1.3] - 2026-12-24

### Added
- Zero-wake Linux NVIDIA Jetson NVDLA platform NPU discovery across both the C11 NIF and `pure_erlang` backend (`/sys/bus/platform/drivers/nvdla`, DeviceTree `nvidia,*-nvdla`, `/dev/nvhost-nvdla*`), normalized to `vendor: "NVIDIA"` and `family: "nvdla"` with DRM `accel/` coexistence and non-NVDLA block exclusion.

## [0.1.2] - 2026-12-21

### Changed
- Deduplicate PCI and USB NPU vendor/device allowlists into shared `src/silico_npu_ids.erl` and replace the 13-tuple Linux probe accumulator with a clean `lists:foldl` pipeline.

### Fixed
- Harden integer, hex, USB ID masking, and device-node parsing in both the C NIF and `pure_erlang` backend, enforce deterministic sorted sysfs directory enumeration, align numeric file caps and nested sysfs error propagation/warning prefixes, and add regression coverage for dual-Coral PCIe switches (`G650-06076-01`) and allowlist source parity.

## [0.1.1] - 2026-12-16

### Added
- Linux Phase 1 discovery for Hailo v5 (`/sys/class/hailo1x` -> `/dev/h1x-*`), downstream Rockchip BSP `/sys/bus/platform/drivers/RKNPU` (`/dev/dri/renderD*` or `/dev/rknpu` + `devfreq`), Tenstorrent (`/sys/class/tenstorrent`), Axelera Metis (`/sys/class/metis`), MemryX (`/sys/class/memx_pcie`), and legacy `/sys/class/habanalabs`.
- Zero-wake Intel `intel_vpu` (`ivpu`) frequency telemetry from `freq/{hw_min_freq,hw_max_freq,current_freq}` with legacy `npu_*_frequency_mhz` fallback.
- Upstream Linux `drivers/accel` and vendor PCI/USB IDs across Intel `ivpu`, AMD `amdxdna`, Qualcomm `qaic`, Habana Goya / Gaudi 3, Hailo-15L / Mars, Tenstorrent Grayskull / Wormhole / Blackhole, MemryX, and Intel Movidius NCS1.
- Cloud TPU VFIO `cdev` (`/dev/vfio/devices/<vdev>` + `/dev/iommu`) and `noiommu` (`/dev/vfio/noiommu-<gid>`, `noiommu-vfioN`) device-node support.

### Fixed
- Replace incorrect Axelera Metis PCI ID (`0x1f9d:0x0100`) with real `0x1f9d:{0x1100,0x11aa,0x0001}` IDs and `"axl"` / `"metis"` driver classification.
- Skip parentless `/sys/class/accel/accel_controlD*` and `/sys/class/habanalabs/hl_controlD*` control nodes so `habanalabs` does not emit phantom `soc` devices.
- Handle 1-byte `CFData` (`revision-id`) in the macOS C NIF, mask PCI `revision`/`pci_class` in `pure_erlang`, sort `devfreq` entries deterministically, skip `pmgr` queries on macOS hosts without `H11ANEIn`, support `/dev/fastrpc-cdsp*-secure` fallback when only the secure node is mounted, and remove overly broad `qcom,*` DeviceTree fallback matching.

## [0.1.0] - 2026-12-16

### Added
- Single unified zero-dependency Hex package (`silico_npu`) supporting Erlang (`rebar3`), Elixir (`mix`), and Gleam (`gleam`) from one repository root.
- Strictly read-only, non-intrusive live NPU discovery via optional C11 NIF (`c_src/silico_npu_nif.c`) and zero-dependency pure-Erlang OS probes (`sysfs` on Linux, isolated `ioreg` text parser on macOS).
- Multi-NPU discovery across macOS (Apple Neural Engine `H11ANEIn` + `pmgr` DVFS clock range, USB NPUs such as Google Coral / Intel Movidius, PCIe NPU allowlist) and Linux (`/sys/class/accel` mainline DRM accelerators, `/sys/class/hailo_chardev`, `/sys/class/apex`, Arm China Zhouyi `armchina`/`aipu` + `devfreq`, Qualcomm `cdsp` `remoteproc`/`fastrpc`, and explicit-allowlist PCIe/USB discovery).
- Strict audio/sensor/modem DSP, video codec, ISP, GPU, and non-NPU crypto exclusion; two-phase canonical physical path deduplication; integer PCIe MT/s and USB bps link speeds; read-only `/dev/*` permission checks via `lstat` + `access(R_OK | W_OK)`.
- Open namespaced `"npu.*"` `capabilities/0,1` projection composable with `silico_cpu`, human-readable `format_devices/0,1`, JSON-encodable maps/structs (`Jason.Encoder`, Elixir `JSON.Encoder`, OTP `json:encode/1`), and pure-Erlang prebuilt NIF fetcher (`scripts/fetch_nif.erl`).
