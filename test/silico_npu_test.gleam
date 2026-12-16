import silico/npu
import silico/npu/types.{MethodPureErlang, PureErlang}

pub fn main() {
  test_live_probe()
  test_pure_erlang_probe()
  Nil
}

fn test_live_probe() {
  let assert Ok(snap) = npu.probe()
  let assert True = snap.vsn == 1
  let assert Ok(devs) = npu.devices()
  let assert True = list_len(devs) == list_len(snap.devices)

  let assert Ok(caps) = npu.capabilities()
  let assert True = has_cap(caps, "npu.count")
  let assert True = has_cap(caps, "npu.families")
  let assert True = has_cap(caps, "npu.probe_complete")

  let assert Ok(summary) = npu.format_devices()
  let assert True = summary != ""
  Nil
}

fn test_pure_erlang_probe() {
  let assert Ok(snap) = npu.probe_with(PureErlang)
  let assert MethodPureErlang = snap.probe.method
  Nil
}

fn list_len(items: List(a)) -> Int {
  case items {
    [] -> 0
    [_, ..rest] -> 1 + list_len(rest)
  }
}

fn has_cap(caps: List(#(String, a)), target: String) -> Bool {
  case caps {
    [] -> False
    [#(k, _), ..rest] ->
      case k == target {
        True -> True
        False -> has_cap(rest, target)
      }
  }
}
