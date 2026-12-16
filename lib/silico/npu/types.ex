defmodule Silico.NPU.Types do
  @moduledoc """
  Structured types returned by `Silico.NPU`.
  """

  defmodule Probe do
    @moduledoc "Metadata describing how the NPU snapshot was collected."
    @enforce_keys [:method, :complete]
    defstruct [:method, :complete, warnings: []]

    @type method :: :nif | :pure_erlang
    @type t :: %__MODULE__{
            method: method(),
            complete: boolean(),
            warnings: [String.t()]
          }
  end

  defmodule Host do
    @moduledoc "Host OS, architecture, and kernel release string."
    @enforce_keys [:os, :arch]
    defstruct [:os, :arch, :kernel_release]

    @type t :: %__MODULE__{
            os: atom(),
            arch: atom(),
            kernel_release: String.t() | nil
          }
  end

  defmodule PCI do
    @moduledoc """
    PCIe attachment and link metadata for PCI-connected NPUs.

    Link speeds are normalized to integer megatransfers per second (`*_link_speed_mts`,
    for example `5000` for `5.0 GT/s PCIe`). `max_link_*` reflects the endpoint device's
    advertised capability, not necessarily the upstream slot capability.
    """
    defstruct [
      :slot,
      :vendor_id,
      :device_id,
      :subsystem_vendor_id,
      :subsystem_device_id,
      :revision,
      :pci_class,
      :current_link_speed_mts,
      :current_link_width,
      :max_link_speed_mts,
      :max_link_width
    ]

    @type t :: %__MODULE__{
            slot: String.t() | nil,
            vendor_id: non_neg_integer() | nil,
            device_id: non_neg_integer() | nil,
            subsystem_vendor_id: non_neg_integer() | nil,
            subsystem_device_id: non_neg_integer() | nil,
            revision: non_neg_integer() | nil,
            pci_class: non_neg_integer() | nil,
            current_link_speed_mts: pos_integer() | nil,
            current_link_width: pos_integer() | nil,
            max_link_speed_mts: pos_integer() | nil,
            max_link_width: pos_integer() | nil
          }
  end

  defmodule USB do
    @moduledoc """
    USB attachment and link metadata for USB-connected NPUs.

    Link speed is normalized to integer bits per second (`speed_bps`, for example
    `480_000_000` for USB 2.0 High-Speed and `5_000_000_000` for USB 3.0 SuperSpeed).
    """
    defstruct [
      :vendor_id,
      :product_id,
      :bcd_device,
      :bcd_usb,
      :bus_number,
      :device_address,
      :location_id,
      :speed_bps,
      :port_path
    ]

    @type t :: %__MODULE__{
            vendor_id: non_neg_integer() | nil,
            product_id: non_neg_integer() | nil,
            bcd_device: non_neg_integer() | nil,
            bcd_usb: non_neg_integer() | nil,
            bus_number: pos_integer() | nil,
            device_address: pos_integer() | nil,
            location_id: non_neg_integer() | nil,
            speed_bps: pos_integer() | nil,
            port_path: String.t() | nil
          }
  end

  defmodule Device do
    @moduledoc """
    Normalized NPU accelerator descriptor.

    `accessible` is populated if and only if `device_path` is present, and reflects a
    read-only filesystem permission check (`access(path, R_OK | W_OK)` in the NIF or
    `file:read_file_info/2` in `pure_erlang`) without opening the device node. It does
    not guarantee runtime availability under SELinux, device cgroups, or exclusive-open
    contention.
    """
    @enforce_keys [:name, :bus, :state]
    defstruct [
      :id,
      :name,
      :vendor,
      :family,
      :architecture,
      :model,
      :bus,
      :driver,
      :driver_version,
      :state,
      :device_path,
      :accessible,
      :cores,
      :min_freq_khz,
      :max_freq_khz,
      :cur_freq_khz,
      :numa_node,
      :pci,
      :usb,
      iommu_groups: [],
      details: %{}
    ]

    @type bus :: :soc | :pci | :usb | :unknown
    @type state :: :ready | :needs_firmware | :offline | :crashed | :unknown
    @type detail_value :: String.t() | integer() | boolean() | [String.t()] | [integer()]

    @type t :: %__MODULE__{
            id: String.t() | nil,
            name: String.t(),
            vendor: String.t() | nil,
            family: String.t() | nil,
            architecture: String.t() | nil,
            model: String.t() | nil,
            bus: bus(),
            driver: String.t() | nil,
            driver_version: String.t() | nil,
            state: state(),
            device_path: String.t() | nil,
            accessible: boolean() | nil,
            cores: pos_integer() | nil,
            min_freq_khz: pos_integer() | nil,
            max_freq_khz: pos_integer() | nil,
            cur_freq_khz: pos_integer() | nil,
            numa_node: non_neg_integer() | nil,
            iommu_groups: [non_neg_integer()],
            pci: PCI.t() | nil,
            usb: USB.t() | nil,
            details: %{String.t() => detail_value()}
          }
  end

  defmodule Snapshot do
    @moduledoc "Live read-only NPU discovery snapshot."
    @derive {Inspect, except: [:raw_erlang]}
    @enforce_keys [:vsn, :probe, :host]
    defstruct [:vsn, :probe, :host, devices: [], raw_erlang: nil]

    @type t :: %__MODULE__{
            vsn: pos_integer(),
            probe: Probe.t(),
            host: Host.t(),
            devices: [Device.t()],
            raw_erlang: map() | nil
          }
  end
end

if Code.ensure_loaded?(Jason.Encoder) do
  for mod <- [
        Silico.NPU.Types.Probe,
        Silico.NPU.Types.Host,
        Silico.NPU.Types.PCI,
        Silico.NPU.Types.USB,
        Silico.NPU.Types.Device
      ] do
    defimpl Jason.Encoder, for: mod do
      def encode(struct, opts) do
        struct |> Map.from_struct() |> Jason.Encode.map(opts)
      end
    end
  end

  defimpl Jason.Encoder, for: Silico.NPU.Types.Snapshot do
    def encode(snap, opts) do
      snap
      |> Map.from_struct()
      |> Map.delete(:raw_erlang)
      |> Jason.Encode.map(opts)
    end
  end
end

if Code.ensure_loaded?(JSON.Encoder) do
  for mod <- [
        Silico.NPU.Types.Probe,
        Silico.NPU.Types.Host,
        Silico.NPU.Types.PCI,
        Silico.NPU.Types.USB,
        Silico.NPU.Types.Device
      ] do
    defimpl JSON.Encoder, for: mod do
      def encode(struct, encoder) do
        struct |> Map.from_struct() |> encoder.(encoder)
      end
    end
  end

  defimpl JSON.Encoder, for: Silico.NPU.Types.Snapshot do
    def encode(snap, encoder) do
      snap
      |> Map.from_struct()
      |> Map.delete(:raw_erlang)
      |> encoder.(encoder)
    end
  end
end
