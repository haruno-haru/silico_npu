defmodule Silico.NPUTest do
  use ExUnit.Case, async: true

  alias Silico.NPU
  alias Silico.NPU.Types.{Device, Host, PCI, Probe, Snapshot, USB}

  test "probes live host NPU devices, capabilities, formatted output, and JSON" do
    assert {:ok, %Snapshot{vsn: 1} = snap} = NPU.probe()
    assert %Probe{method: method, complete: complete} = snap.probe
    assert method in [:nif, :pure_erlang]
    assert is_boolean(complete)
    assert %Host{} = snap.host
    assert is_list(snap.devices)

    assert {:ok, devs} = NPU.devices(snap)
    assert devs == snap.devices

    assert {:ok, caps} = NPU.capabilities(snap)
    assert caps["npu.count"] == length(devs)
    assert is_integer(caps["npu.ready_count"])
    assert is_integer(caps["npu.accessible_count"])
    assert is_list(caps["npu.families"])
    assert is_list(caps["npu.buses"])
    assert is_list(caps["npu.drivers"])
    assert caps["npu.probe_complete"] == complete
    assert Enum.all?(Map.keys(caps), &String.starts_with?(&1, "npu."))

    assert {:ok, summary} = NPU.format_devices(snap)
    assert summary =~ "Silico.NPU"

    refute inspect(snap) =~ "raw_erlang"

    if Code.ensure_loaded?(Jason) do
      encoded = Jason.encode!(snap)
      refute encoded =~ "raw_erlang"
      decoded = Jason.decode!(encoded)
      assert decoded["vsn"] == 1
      assert is_list(decoded["devices"])
    end

    if Code.ensure_loaded?(JSON) do
      encoded = JSON.encode!(snap)
      refute encoded =~ "raw_erlang"
      decoded = JSON.decode!(encoded)
      assert decoded["vsn"] == 1
      assert is_list(decoded["devices"])
    end
  end

  test "supports :pure_erlang method and enforces strict live-probe options" do
    assert {:ok, %Snapshot{probe: %Probe{method: :pure_erlang}}} = NPU.probe(method: :pure_erlang)
    assert {:error, {:unknown_options, [:force_refresh]}} = NPU.probe(force_refresh: true)
    assert {:error, {:invalid_method, :beam}} = NPU.probe(method: :beam)
    assert {:error, {:invalid_method, :bogus}} = NPU.probe(method: :bogus)
  end

  test "matches full normalized snapshot between :nif and :pure_erlang" do
    if NPU.nif_loaded?() do
      assert {:ok, %Snapshot{probe: %Probe{method: :nif}} = nif_snap} = NPU.probe(method: :nif)

      assert {:ok, %Snapshot{probe: %Probe{method: :pure_erlang}} = pure_snap} =
               NPU.probe(method: :pure_erlang)

      assert nif_snap.vsn == pure_snap.vsn
      assert nif_snap.host == pure_snap.host
      assert nif_snap.probe.complete == pure_snap.probe.complete
      assert nif_snap.probe.warnings == pure_snap.probe.warnings
      assert length(nif_snap.devices) == length(pure_snap.devices)

      Enum.zip(nif_snap.devices, pure_snap.devices)
      |> Enum.each(fn {d1, d2} ->
        assert is_integer(d1.cur_freq_khz) == is_integer(d2.cur_freq_khz)
        assert %{d1 | cur_freq_khz: nil} == %{d2 | cur_freq_khz: nil}
      end)

      assert {:ok, nif_caps} = NPU.capabilities(nif_snap)
      assert {:ok, pure_caps} = NPU.capabilities(pure_snap)
      assert nif_caps == pure_caps
    else
      assert {:ok, %Snapshot{probe: %Probe{method: :pure_erlang}}} = NPU.probe()
      assert {:error, :nif_not_loaded} = NPU.probe(method: :nif)
    end
  end

  test "converts normalized Erlang PCI and USB maps into typed Elixir structs" do
    raw = %{
      os: :linux,
      arch: :aarch64,
      kernel_release: "6.18.0",
      complete: true,
      warnings: [],
      raw_devices: [
        %{
          id: "/sys/devices/pci0001:00/0001:01:00.0",
          name: "hailo0",
          bus: :pci,
          phase: 1,
          driver: "hailo",
          driver_version: "4.23.0",
          state: :ready,
          device_path: "/dev/hailo0",
          accessible: true,
          pci: %{
            slot: "0001:01:00.0",
            vendor_id: 0x1E60,
            device_id: 0x2864,
            current_link_speed_raw: "5.0 GT/s PCIe",
            current_link_width: 1
          },
          details: %{"linux.subsystem" => "hailo_chardev"}
        },
        %{
          id: "/sys/devices/usb1/1-3",
          name: "1-3",
          bus: :usb,
          phase: 2,
          device_path: "/dev/bus/usb/001/006",
          accessible: true,
          usb: %{
            vendor_id: 0x1A6E,
            product_id: 0x089A,
            bus_number: 1,
            device_address: 6,
            speed_mbps_raw: "480",
            port_path: "1-3"
          },
          details: %{"linux.subsystem" => "usb"}
        }
      ]
    }

    snap = :silico_npu.normalize_raw(raw, :nif) |> NPU.from_erlang()

    assert [
             %Device{pci: %PCI{} = pci, usb: nil} = hailo,
             %Device{usb: %USB{} = usb, pci: nil} = coral
           ] =
             snap.devices

    assert hailo.vendor == "Hailo"
    assert hailo.family == "hailo-8"
    assert hailo.model == nil
    assert pci.current_link_speed_mts == 5000
    assert pci.current_link_width == 1

    assert coral.vendor == "Google"
    assert coral.family == "edge-tpu"
    assert coral.model == "usb-accelerator"
    assert coral.state == :needs_firmware
    assert usb.speed_bps == 480_000_000
  end

  test "normalizes Tegra NVDLA devices across generations into typed structs with dedup" do
    raw = %{
      os: :linux,
      arch: :aarch64,
      kernel_release: "5.15.0",
      complete: true,
      warnings: [],
      raw_devices: [
        %{
          id: "/sys/devices/platform/13e10000.host1x/15880000.nvdla0",
          name: "nvdla0",
          bus: :soc,
          phase: 1,
          driver: "nvdla",
          state: :ready,
          device_path: "/dev/nvhost-nvdla0",
          accessible: true,
          iommu_groups: [28],
          details: %{
            "linux.subsystem" => "platform",
            "dt.compatible" => "nvidia,tegra194-nvdla",
            "linux.dev_major" => 506,
            "linux.dev_minor" => 53,
            "linux.power_runtime_status" => "suspended"
          }
        },
        %{
          id: "/sys/devices/platform/13e10000.host1x/158c0000.nvdla1",
          name: "nvdla1",
          bus: :soc,
          phase: 1,
          driver: "nvdla",
          state: :ready,
          device_path: "/dev/nvhost-nvdla1",
          accessible: true,
          iommu_groups: [29],
          details: %{
            "linux.subsystem" => "platform",
            "dt.compatible" => "nvidia,tegra194-nvdla",
            "linux.dev_major" => 506,
            "linux.dev_minor" => 57,
            "linux.power_runtime_status" => "suspended"
          }
        },
        # Phase 2 platform scan duplicate for nvdla0 must deduplicate cleanly
        %{
          id: "/sys/devices/platform/13e10000.host1x/15880000.nvdla0",
          name: "nvdla0",
          bus: :soc,
          phase: 2,
          driver: "nvdla",
          state: :unknown,
          details: %{
            "linux.subsystem" => "platform",
            "dt.compatible" => "nvidia,tegra194-nvdla"
          }
        },
        # Unbound Tegra234 NVDLA discovered via DeviceTree allowlist
        %{
          id: "/sys/devices/platform/host1x/15880000.nvdla0",
          name: "nvdla0",
          bus: :soc,
          phase: 2,
          state: :unknown,
          details: %{
            "linux.subsystem" => "platform",
            "dt.compatible" => "nvidia,tegra234-nvdla"
          }
        }
      ]
    }

    snap = :silico_npu.normalize_raw(raw, :nif) |> NPU.from_erlang()

    assert [
             %Device{name: "nvdla0", device_path: "/dev/nvhost-nvdla0"} = dla0,
             %Device{name: "nvdla1", device_path: "/dev/nvhost-nvdla1"} = dla1,
             %Device{name: "nvdla0", device_path: nil} = t234_unbound
           ] = snap.devices

    assert dla0.vendor == "NVIDIA"
    assert dla0.family == "nvdla"
    assert dla0.bus == :soc
    assert dla0.driver == "nvdla"
    assert dla0.state == :ready
    assert dla0.accessible == true
    assert dla0.iommu_groups == [28]
    assert dla0.details["dt.compatible"] == "nvidia,tegra194-nvdla"

    assert dla1.vendor == "NVIDIA"
    assert dla1.family == "nvdla"
    assert dla1.state == :ready
    assert dla1.accessible == true
    assert dla1.iommu_groups == [29]

    assert t234_unbound.vendor == "NVIDIA"
    assert t234_unbound.family == "nvdla"
    assert t234_unbound.bus == :soc
    assert t234_unbound.driver == nil
    assert t234_unbound.state == :unknown
    assert t234_unbound.accessible == nil
    assert t234_unbound.details["dt.compatible"] == "nvidia,tegra234-nvdla"

    assert {:ok, caps} = NPU.capabilities(snap)
    assert caps["npu.count"] == 3
    assert caps["npu.ready_count"] == 2
    assert caps["npu.accessible_count"] == 2
    assert caps["npu.families"] == ["nvdla"]
    assert caps["npu.buses"] == ["soc"]
    assert caps["npu.drivers"] == ["nvdla"]

    assert {:ok, summary} = NPU.format_devices(snap)

    assert summary =~
             "nvdla0  NVIDIA / nvdla  bus=soc  state=ready  dev=/dev/nvhost-nvdla0 (rw)  driver=nvdla"

    assert summary =~
             "nvdla1  NVIDIA / nvdla  bus=soc  state=ready  dev=/dev/nvhost-nvdla1 (rw)  driver=nvdla"
  end

  test "normalizes Google Tensor SoC Edge TPU devices with class-entry deduplication" do
    raw = %{
      os: :linux,
      arch: :aarch64,
      kernel_release: "6.1.0",
      complete: true,
      warnings: [],
      raw_devices: [
        # Duplicate /sys/class/edgetpu entries (edgetpu-soc and janeiro) for one physical device
        %{
          id: "/sys/devices/platform/1ce00000.janeiro",
          name: "edgetpu-soc",
          bus: :soc,
          phase: 1,
          state: :ready,
          device_path: "/dev/edgetpu-soc",
          accessible: false,
          details: %{"linux.subsystem" => "edgetpu"}
        },
        %{
          id: "/sys/devices/platform/1ce00000.janeiro",
          name: "janeiro",
          bus: :soc,
          phase: 1,
          driver: "edgetpu_platform",
          driver_version: "1.0",
          state: :ready,
          device_path: "/dev/edgetpu",
          accessible: true,
          iommu_groups: [7],
          details: %{
            "linux.subsystem" => "edgetpu",
            "dt.compatible" => "google,darwinn",
            "linux.dev_major" => 487,
            "linux.dev_minor" => 0,
            "edgetpu.firmware_version" => "1.0 vii=2 kci=3",
            "edgetpu.firmware_type" => "prod"
          }
        },
        # Platform allowlist scan duplicate for the same device must deduplicate cleanly
        %{
          id: "/sys/devices/platform/1ce00000.janeiro",
          name: "janeiro",
          bus: :soc,
          phase: 2,
          driver: "edgetpu_platform",
          state: :unknown,
          details: %{"linux.subsystem" => "platform", "dt.compatible" => "google,darwinn"}
        },
        # Unbound Tensor G4 platform node
        %{
          id: "/sys/devices/platform/1ce00000.zucca",
          name: "zucca",
          bus: :soc,
          phase: 2,
          state: :unknown,
          details: %{"linux.subsystem" => "platform", "dt.compatible" => "google,edgetpu-zucca"}
        }
      ]
    }

    snap = :silico_npu.normalize_raw(raw, :nif) |> NPU.from_erlang()

    assert [
             %Device{name: "janeiro", device_path: "/dev/edgetpu"} = g2,
             %Device{name: "zucca", device_path: nil} = g4
           ] = snap.devices

    assert g2.vendor == "Google"
    assert g2.family == "edge-tpu"
    assert g2.bus == :soc
    assert g2.driver == "edgetpu_platform"
    assert g2.driver_version == "1.0"
    assert g2.state == :ready
    assert g2.accessible == true
    assert g2.iommu_groups == [7]
    assert g2.details["dt.compatible"] == "google,darwinn"
    assert g2.details["edgetpu.firmware_version"] == "1.0 vii=2 kci=3"
    assert g2.details["edgetpu.firmware_type"] == "prod"

    assert g4.vendor == "Google"
    assert g4.family == "edge-tpu"
    assert g4.bus == :soc
    assert g4.driver == nil
    assert g4.state == :unknown
    assert g4.accessible == nil

    assert {:ok, caps} = NPU.capabilities(snap)
    assert caps["npu.count"] == 2
    assert caps["npu.ready_count"] == 1
    assert caps["npu.accessible_count"] == 1
    assert caps["npu.families"] == ["edge-tpu"]
    assert caps["npu.buses"] == ["soc"]
    assert caps["npu.drivers"] == ["edgetpu_platform"]

    assert {:ok, summary} = NPU.format_devices(snap)

    assert summary =~
             "janeiro  Google / edge-tpu  bus=soc  state=ready  dev=/dev/edgetpu (rw)  driver=edgetpu_platform 1.0"
  end
end
