//// Read-only, non-intrusive NPU accelerator discovery, bus/link geometry,
//// permissions, and capabilities introspection for Gleam on the BEAM.
////
//// All probes run live without internal caching because USB and PCIe NPUs can
//// hotplug, re-enumerate after firmware loading, or change permissions at runtime.

import silico/npu/types.{
  type CapabilityValue, type Device, type ProbeError, type ProbeMethod,
  type Snapshot, Auto,
}

/// Returns `True` when the optional C11 NIF is loaded and enabled in the current BEAM node.
@external(erlang, "silico_npu_gleam_ffi", "nif_loaded")
pub fn nif_loaded() -> Bool

/// Performs a live read-only probe of host NPU accelerators using `Auto`.
pub fn probe() -> Result(Snapshot, ProbeError) {
  probe_with(Auto)
}

/// Performs a live read-only probe using an explicit method (`Auto`, `Nif`, `PureErlang`).
@external(erlang, "silico_npu_gleam_ffi", "probe")
pub fn probe_with(method: ProbeMethod) -> Result(Snapshot, ProbeError)

/// Returns the detected NPU devices using `Auto`.
pub fn devices() -> Result(List(Device), ProbeError) {
  devices_with(Auto)
}

/// Returns the detected NPU devices using an explicit method.
pub fn devices_with(method: ProbeMethod) -> Result(List(Device), ProbeError) {
  case probe_with(method) {
    Ok(snap) -> Ok(snap.devices)
    Error(err) -> Error(err)
  }
}

/// Returns the open namespaced `npu.*` capability vector using `Auto`.
pub fn capabilities() -> Result(List(#(String, CapabilityValue)), ProbeError) {
  capabilities_with(Auto)
}

/// Returns the open namespaced `npu.*` capability vector using an explicit method.
@external(erlang, "silico_npu_gleam_ffi", "capabilities")
pub fn capabilities_with(
  method: ProbeMethod,
) -> Result(List(#(String, CapabilityValue)), ProbeError)

/// Formats detected NPU devices as a human-readable multi-line summary using `Auto`.
pub fn format_devices() -> Result(String, ProbeError) {
  format_devices_with(Auto)
}

/// Formats detected NPU devices using an explicit method.
@external(erlang, "silico_npu_gleam_ffi", "format_devices")
pub fn format_devices_with(method: ProbeMethod) -> Result(String, ProbeError)
