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
end
