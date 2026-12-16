//// Structured types for `silico/npu`.
////
//// Optional hardware metadata uses Gleam's built-in `Result(a, Nil)` so the
//// unified `silico_npu` Hex package requires zero external runtime dependencies.

pub type ProbeMethod {
  Auto
  Nif
  PureErlang
}

pub type ActiveMethod {
  MethodNif
  MethodPureErlang
}

pub type Bus {
  Soc
  Pci
  Usb
  UnknownBus
}

pub type DeviceState {
  Ready
  NeedsFirmware
  Offline
  Crashed
  UnknownState
}

pub type ProbeError {
  NifNotLoaded
  UnsupportedOs
  InvalidMethod(String)
  ProbeFailed(String)
}

pub type DetailValue {
  DetailString(String)
  DetailInt(Int)
  DetailBool(Bool)
  DetailStringList(List(String))
  DetailIntList(List(Int))
}

pub type CapabilityValue {
  CapString(String)
  CapInt(Int)
  CapBool(Bool)
  CapStringList(List(String))
}

pub type Probe {
  Probe(method: ActiveMethod, complete: Bool, warnings: List(String))
}

pub type Host {
  Host(os: String, arch: String, kernel_release: Result(String, Nil))
}

pub type PciInfo {
  PciInfo(
    slot: Result(String, Nil),
    vendor_id: Result(Int, Nil),
    device_id: Result(Int, Nil),
    subsystem_vendor_id: Result(Int, Nil),
    subsystem_device_id: Result(Int, Nil),
    revision: Result(Int, Nil),
    pci_class: Result(Int, Nil),
    current_link_speed_mts: Result(Int, Nil),
    current_link_width: Result(Int, Nil),
    max_link_speed_mts: Result(Int, Nil),
    max_link_width: Result(Int, Nil),
  )
}

pub type UsbInfo {
  UsbInfo(
    vendor_id: Result(Int, Nil),
    product_id: Result(Int, Nil),
    bcd_device: Result(Int, Nil),
    bcd_usb: Result(Int, Nil),
    bus_number: Result(Int, Nil),
    device_address: Result(Int, Nil),
    location_id: Result(Int, Nil),
    speed_bps: Result(Int, Nil),
    port_path: Result(String, Nil),
  )
}

pub type Device {
  Device(
    id: Result(String, Nil),
    name: String,
    vendor: Result(String, Nil),
    family: Result(String, Nil),
    architecture: Result(String, Nil),
    model: Result(String, Nil),
    bus: Bus,
    driver: Result(String, Nil),
    driver_version: Result(String, Nil),
    state: DeviceState,
    device_path: Result(String, Nil),
    accessible: Result(Bool, Nil),
    cores: Result(Int, Nil),
    min_freq_khz: Result(Int, Nil),
    max_freq_khz: Result(Int, Nil),
    cur_freq_khz: Result(Int, Nil),
    numa_node: Result(Int, Nil),
    iommu_groups: List(Int),
    pci: Result(PciInfo, Nil),
    usb: Result(UsbInfo, Nil),
    details: List(#(String, DetailValue)),
  )
}

pub type Snapshot {
  Snapshot(vsn: Int, probe: Probe, host: Host, devices: List(Device))
}
