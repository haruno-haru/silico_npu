defmodule Silico.NPU do
  @moduledoc """
  Read-only, non-intrusive NPU accelerator discovery, bus/link geometry,
  permissions, and capabilities introspection for the BEAM.

  `silico_npu` ships as a single Hex package usable directly from Erlang
  (`:silico_npu`), Elixir (`Silico.NPU`), and Gleam (`silico/npu`) with zero
  runtime dependencies.

  ## Live Probing

  - `silico_npu` never persists or caches snapshots internally because USB and
    PCIe NPUs can hotplug, re-enumerate after firmware loading, or change device
    permissions and clock rates at runtime.
  - `probe/0,1`, as well as `devices/0`, `capabilities/0`, `format_devices/0`,
    and calling those `/1` helpers with an options keyword list instead of a
    `%Snapshot{}`, always perform a fresh live probe.
  - If you want to persist or reuse a snapshot without re-probing, store the
    returned `%Snapshot{}` yourself and pass it into `devices/1`,
    `capabilities/1`, or `format_devices/1`.

  ## Read-Only Guarantee

  - Never `open()`s NPU `/dev/*` nodes, never issues vendor ioctls, and never
    loads firmware or reads PCI `config`/`vpd` registers.
  - Excludes audio/sensor/modem DSPs, video codec engines, ISPs, GPUs, and
    non-NPU crypto accelerators.

  ## Probe Methods

  - `:auto` (default) -- uses the optional zero-dependency C11 NIF when loaded,
    falling back to pure-Erlang OS probing (Linux `sysfs` or macOS `ioreg`).
  - `:nif` -- requires the C11 NIF (`IOKit` on macOS; read-only `sysfs` +
    `lstat`/`access` on Linux).
  - `:pure_erlang` -- never uses the NIF; reads Linux `sysfs` or macOS `ioreg`
    directly in pure Erlang.

  To disable NIF compilation and loading, set `SILICO_NPU_NO_NIF=1` or
  `SILICO_NPU_PURE_ERLANG=1`, or configure `config :silico_npu, nif: false`.
  Environment variables strictly take precedence over application configuration.
  """

  alias Silico.NPU.Types.{Device, Host, PCI, Probe, Snapshot, USB}

  @type opt :: {:method, :auto | :nif | :pure_erlang}

  @doc "Returns `true` if the optional C11 NIF is loaded and enabled in the current BEAM node."
  @spec nif_loaded?() :: boolean()
  def nif_loaded? do
    :silico_npu.nif_loaded()
  end

  @doc "Performs a live read-only probe of host NPU accelerators."
  @spec probe([opt()]) :: {:ok, Snapshot.t()} | {:error, term()}
  def probe(opts \\ []) when is_list(opts) do
    with {:ok, erl_opts} <- normalize_opts(opts),
         {:ok, erl_map} <- :silico_npu.probe(erl_opts) do
      {:ok, from_erlang(erl_map)}
    end
  end

  @doc "Bang variant of `probe/1`."
  @spec probe!([opt()]) :: Snapshot.t()
  def probe!(opts \\ []) do
    case probe(opts) do
      {:ok, snap} -> snap
      {:error, reason} -> raise RuntimeError, "Silico.NPU probe failed: #{inspect(reason)}"
    end
  end

  @doc "Returns the detected NPU devices from a `%Snapshot{}` or a live probe."
  @spec devices(Snapshot.t() | [opt()]) :: {:ok, [Device.t()]} | {:error, term()}
  def devices(arg \\ [])
  def devices(%Snapshot{devices: devs}), do: {:ok, devs}

  def devices(opts) when is_list(opts) do
    with {:ok, %Snapshot{devices: devs}} <- probe(opts), do: {:ok, devs}
  end

  @doc """
  Projects a snapshot into an open namespaced capability map (`"npu.*"`),
  designed to merge cleanly with `Silico.CPU.capabilities/1`.
  """
  @spec capabilities(Snapshot.t() | [opt()]) :: {:ok, %{String.t() => term()}} | {:error, term()}
  def capabilities(arg \\ [])

  def capabilities(%Snapshot{raw_erlang: raw}) when is_map(raw),
    do: :silico_npu.capabilities(raw)

  def capabilities(opts) when is_list(opts) do
    with {:ok, erl_opts} <- normalize_opts(opts) do
      :silico_npu.capabilities(erl_opts)
    end
  end

  @doc "Formats detected NPU devices as a human-readable multi-line summary."
  @spec format_devices(Snapshot.t() | [opt()]) :: {:ok, String.t()} | {:error, term()}
  def format_devices(arg \\ [])

  def format_devices(%Snapshot{raw_erlang: raw}) when is_map(raw),
    do: :silico_npu.format_devices(raw)

  def format_devices(opts) when is_list(opts) do
    with {:ok, erl_opts} <- normalize_opts(opts) do
      :silico_npu.format_devices(erl_opts)
    end
  end

  @doc "Converts a normalized `:silico_npu` Erlang map into a `%Silico.NPU.Types.Snapshot{}` struct."
  @spec from_erlang(map()) :: Snapshot.t()
  def from_erlang(%{vsn: vsn, probe: probe, host: host, devices: devices} = raw) do
    %Snapshot{
      vsn: vsn,
      probe: %Probe{
        method: probe.method,
        complete: probe.complete,
        warnings: Map.get(probe, :warnings, [])
      },
      host: %Host{
        os: host.os,
        arch: host.arch,
        kernel_release: u(Map.get(host, :kernel_release))
      },
      devices: Enum.map(devices, &to_device/1),
      raw_erlang: raw
    }
  end

  defp normalize_opts(opts) do
    case Keyword.validate(opts, method: :auto) do
      {:ok, valid} ->
        {:ok, Map.new(valid)}

      {:error, bad_keys} ->
        {:error, {:unknown_options, bad_keys |> Enum.uniq() |> Enum.sort()}}
    end
  end

  defp u(:undefined), do: nil
  defp u(val), do: val

  defp to_device(m) do
    %Device{
      id: u(Map.get(m, :id)),
      name: m.name,
      vendor: u(Map.get(m, :vendor)),
      family: u(Map.get(m, :family)),
      architecture: u(Map.get(m, :architecture)),
      model: u(Map.get(m, :model)),
      bus: m.bus,
      driver: u(Map.get(m, :driver)),
      driver_version: u(Map.get(m, :driver_version)),
      state: m.state,
      device_path: u(Map.get(m, :device_path)),
      accessible: u(Map.get(m, :accessible)),
      cores: u(Map.get(m, :cores)),
      min_freq_khz: u(Map.get(m, :min_freq_khz)),
      max_freq_khz: u(Map.get(m, :max_freq_khz)),
      cur_freq_khz: u(Map.get(m, :cur_freq_khz)),
      numa_node: u(Map.get(m, :numa_node)),
      iommu_groups: Map.get(m, :iommu_groups, []),
      pci: to_pci(u(Map.get(m, :pci))),
      usb: to_usb(u(Map.get(m, :usb))),
      details: Map.get(m, :details, %{})
    }
  end

  defp to_pci(nil), do: nil

  defp to_pci(m) when is_map(m) do
    %PCI{
      slot: u(Map.get(m, :slot)),
      vendor_id: u(Map.get(m, :vendor_id)),
      device_id: u(Map.get(m, :device_id)),
      subsystem_vendor_id: u(Map.get(m, :subsystem_vendor_id)),
      subsystem_device_id: u(Map.get(m, :subsystem_device_id)),
      revision: u(Map.get(m, :revision)),
      pci_class: u(Map.get(m, :pci_class)),
      current_link_speed_mts: u(Map.get(m, :current_link_speed_mts)),
      current_link_width: u(Map.get(m, :current_link_width)),
      max_link_speed_mts: u(Map.get(m, :max_link_speed_mts)),
      max_link_width: u(Map.get(m, :max_link_width))
    }
  end

  defp to_usb(nil), do: nil

  defp to_usb(m) when is_map(m) do
    %USB{
      vendor_id: u(Map.get(m, :vendor_id)),
      product_id: u(Map.get(m, :product_id)),
      bcd_device: u(Map.get(m, :bcd_device)),
      bcd_usb: u(Map.get(m, :bcd_usb)),
      bus_number: u(Map.get(m, :bus_number)),
      device_address: u(Map.get(m, :device_address)),
      location_id: u(Map.get(m, :location_id)),
      speed_bps: u(Map.get(m, :speed_bps)),
      port_path: u(Map.get(m, :port_path))
    }
  end
end
