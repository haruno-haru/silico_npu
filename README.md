# silico_npu

Read-only, non-intrusive discovery for dedicated neural and tensor processing
units (NPUs, Edge/Cloud TPUs, and AI accelerators) with bus/link geometry,
device permissions, and capabilities introspection for Erlang, Elixir, and Gleam.

Ships as a single zero-dependency Hex package (`mix`, `rebar3`, `gleam`) with an
optional C11 NIF and zero-dependency pure-Erlang OS probes for Linux and macOS.

```elixir
iex> {:ok, summary} = Silico.NPU.format_devices(); IO.puts(summary)
Silico.NPU (linux/aarch64, method=nif, devices=1)
  [0] accel0  Rockchip / rknpu  bus=soc  state=ready  cores=3  dev=/dev/accel/accel0 (rw)  driver=rocket
:ok
```

<details>
<summary>Show full snapshot output</summary>

```elixir
iex> Silico.NPU.probe()
{:ok,
 #Silico.NPU.Types.Snapshot<
   vsn: 1,
   probe: %Silico.NPU.Types.Probe{method: :nif, complete: true, warnings: []},
   host: %Silico.NPU.Types.Host{
     os: :linux,
     arch: :aarch64,
     kernel_release: "6.18.0"
   },
   devices: [
     %Silico.NPU.Types.Device{
       id: "/sys/devices/platform/rknn",
       name: "accel0",
       vendor: "Rockchip",
       family: "rknpu",
       architecture: nil,
       model: nil,
       bus: :soc,
       driver: "rocket",
       driver_version: nil,
       state: :ready,
       device_path: "/dev/accel/accel0",
       accessible: true,
       cores: 3,
       min_freq_khz: nil,
       max_freq_khz: nil,
       cur_freq_khz: nil,
       numa_node: nil,
       pci: nil,
       usb: nil,
       iommu_groups: [8, 9, 10],
       details: %{
         "dt.compatible" => "rockchip,rk3588-rknn-core",
         "linux.core_nodes" => ["fdab0000.npu", "fdac0000.npu", "fdad0000.npu"],
         "linux.dev_major" => 261,
         "linux.dev_minor" => 0,
         "linux.modalias" => "platform:rknn",
         "linux.subsystem" => "accel"
       }
     }
   ],
   ...
 >}
```

</details>

## Quick Start

### Elixir (`mix`)

```elixir
# mix.exs
def deps do
  [{:silico_npu, "~> 0.1.3"}]
end
```

```elixir
{:ok, summary} = Silico.NPU.format_devices()            # probes live when no snapshot is passed
IO.puts(summary)

{:ok, snap} = Silico.NPU.probe()                        # always probes live (not cached internally)
{:ok, devs} = Silico.NPU.devices(snap)                  # reuses snap; devices/0 or devices(opts) probes live
{:ok, caps} = Silico.NPU.capabilities(snap)             # merges cleanly with Silico.CPU.capabilities/1
json = Jason.encode!(snap)                              # also supports Elixir 1.18+ JSON.encode!/1
```

### Erlang (`rebar3`)

```erlang
%% rebar.config
{deps, [{silico_npu, "0.1.3"}]}.
```

```erlang
{ok, Summary} = silico_npu:format_devices(),            %% probes live when no snapshot is passed
io:format("~ts~n", [Summary]),

{ok, Snap} = silico_npu:probe(),                        %% always probes live (not cached internally)
{ok, Devs} = silico_npu:devices(Snap),                  %% reuses Snap; devices/0 or devices(Opts) probes live
{ok, Caps} = silico_npu:capabilities(Snap),
Json       = iolist_to_binary(json:encode(Snap)).       %% OTP 27+ stdlib json
```

### Gleam (`gleam`)

```toml
# gleam.toml
[dependencies]
silico_npu = ">= 0.1.0 and < 1.0.0"
```

```gleam
import silico/npu
import silico/npu/types.{PureErlang}

pub fn inspect() {
  let assert Ok(summary) = npu.format_devices()         // probes live
  let assert Ok(snap) = npu.probe()                     // probes live (not cached internally)
  let devs = snap.devices                               // reuse snap directly; npu.devices() probes live
  let assert Ok(caps) = npu.capabilities()              // probes live
  let assert Ok(pure) = npu.probe_with(PureErlang)
  #(summary, snap, devs, caps, pure)
}
```

## What It Probes

- **Multi-NPU discovery (`devices`)**: enumerates zero, one, or multiple heterogeneous NPUs on a single host, sorted deterministically by canonical physical device path (`id`).
- **Orthogonal identity (`vendor`, `family`, `architecture`, `model`)**:
  - `family` is a normalized slug derived from OS drivers, DeviceTree/ACPI IDs, IOKit classes, or exact PCI/USB IDs (for example `"ane"`, `"rknpu"`, `"zhouyi"`, `"hexagon"`, `"nvdla"`, `"hailo-8"`, `"edge-tpu"`, `"cloud-tpu"`, `"intel-npu"`, `"amd-xdna"`, `"ethos-u"`, `"qualcomm-ai"`, `"movidius"`, `"gaudi"`).
  - `architecture` is populated only when reported directly by the OS (such as `"h17"` on Apple Neural Engine).
  - `model` is populated only when hardware IDs uniquely identify a single SKU; shared PCI IDs (such as Hailo `1e60:2864`) leave `model` as `nil`.
- **Bus & link geometry (`bus`, `pci`, `usb`)**:
  - `pci`: slot (with domain), PCI IDs, revision, class code, integer `current_link_speed_mts` / `max_link_speed_mts` (e.g., `5000` for `5.0 GT/s PCIe`), and lane widths.
  - `usb`: VID/PID, `bcd_device`, `bcd_usb`, bus/address/location ID, `port_path`, and integer `speed_bps` (e.g., `480_000_000` for USB 2.0, `5_000_000_000` for USB 3.0).
- **Hardware geometry & runtime permissions**: OS-reported core counts (`cores`), clock ranges (`min_freq_khz`, `max_freq_khz`, `cur_freq_khz`), `numa_node`, `iommu_groups`, `driver` / `driver_version` (following `driver/module/version`), `device_path`, and read-only `accessible` permission checks.
- **Open `details` & composable `capabilities`**: source-prefixed raw OS attributes (`iokit.*`, `dt.*`, `acpi.*`, `linux.*`, `remoteproc.*`, `hailo.*`, `pmgr.*`) with closed JSON-safe value types, plus `"npu.*"` capabilities (`npu.count`, `npu.ready_count`, `npu.accessible_count`, `npu.families`, `npu.buses`, `npu.drivers`, `npu.probe_complete`) designed to merge cleanly with `silico_cpu`.

## Live Probing and Read-Only Scope

- **Always live (no internal caching)**: USB and PCIe NPUs can hotplug, re-enumerate after firmware loading, or change permissions and clock frequencies at runtime. `silico_npu` never persists or caches snapshots internally: calling `probe/0,1`, or calling `devices/0`, `capabilities/0`, `format_devices/0` (or passing options instead of a `Snapshot`), always performs a fresh live probe. If you want to persist or reuse a `Snapshot`, store it yourself and pass it into `devices/1`, `capabilities/1`, or `format_devices/1` (or read `snap.devices` directly).
- **Strictly read-only and non-intrusive**: never `open()`s `/dev/*` device nodes, never issues vendor ioctls, never loads firmware, and never reads PCI `config` or `vpd` sysfs files. `accessible` is populated if and only if `device_path` exists (`lstat`), and reflects filesystem permissions (`access(path, R_OK | W_OK)` in the NIF or `file:read_file_info/2` in `pure_erlang`) rather than runtime SELinux, device cgroup, or exclusive-open availability.
- **Strict NPU boundary**: excludes audio/sensor/modem DSPs (`adsp`, `sdsp`, `slpi`, `mpss`, audio `rproc`), video codec engines, ISPs, GPUs, and non-NPU crypto accelerators (such as Intel QAT on PCI class `0x0b4000`). Includes Qualcomm `cdsp*` remoteproc accelerators (`family: "hexagon"`).

## Probe Methods and Disabling the NIF

| Method | Behavior |
| --- | --- |
| `auto` (default) | Uses C11 NIF if loaded, otherwise `pure_erlang`; returns `{:error, :unsupported_os}` on unsupported OS targets. |
| `nif` | Optional C11 NIF (`IOKit` on macOS; read-only `sysfs` + `lstat`/`access` on Linux). |
| `pure_erlang` | No C code; reads Linux `sysfs` via `prim_file` or macOS `/usr/sbin/ioreg` in an isolated helper process. |

NIF opt-out precedence (highest to lowest):

1. `SILICO_NPU_NO_NIF` (`1`/`true`/`yes` disables; `0`/`false`/`no` enables, overriding config/target)
2. `SILICO_NPU_PURE_ERLANG` (same tri-state override)
3. `MIX_TARGET` or `REBAR_TARGET` containing `wasm`
4. App config: `config :silico_npu, nif: false` (Elixir `config.exs` / `runtime.exs`) or `[{silico_npu, [{nif, false}]}]` (Erlang `sys.config`)
5. Default: download a SHA-256 verified prebuilt NIF (for `mix` and `rebar3` on Linux glibc/musl and macOS `aarch64`/`x86_64`, no C compiler required), falling back to local C compilation and then `pure_erlang` if no C toolchain is available. Set `SILICO_NPU_BUILD_FROM_SOURCE=1` to skip prebuilt downloads, or `SILICO_NPU_REQUIRE_NIF=1` to fail the build if the NIF cannot be installed. `gleam build` does not invoke `Makefile` hooks, so pure-Gleam projects run on `pure_erlang` without native hooks by default.

## Platform Support

- **Live hardware tested**: macOS (`aarch64`), Linux (`aarch64`, `x86_64`).
- **Supported Linux discovery paths**: `/sys/class/accel` (mainline DRM accelerators and legacy `/dev/accel*`), `/sys/class/hailo_chardev`, `/sys/class/apex`, `/sys/class/edgetpu` (Google Tensor SoC Edge TPU `edgetpu_platform`, `/dev/edgetpu`), Arm China `armchina` (`/dev/aipu`), NVIDIA Tegra NVDLA (`/sys/bus/platform/drivers/nvdla`, DeviceTree `nvidia,*-nvdla`, `/dev/nvhost-nvdla*`), Qualcomm `cdsp*` `remoteproc` (`/dev/fastrpc-cdsp*`), VFIO-backed Google Cloud TPUs (`/dev/vfio/*`), and explicit-allowlist PCIe/USB discovery.
- **Supported macOS discovery paths**: `IOKit` Apple Neural Engine (`H11ANEIn` + `pmgr`), explicit-allowlist USB (`IOUSBHostDevice`) and PCIe (`IOPCIDevice`) NPUs.

## License

Apache License 2.0 -- see [LICENSE](LICENSE).
