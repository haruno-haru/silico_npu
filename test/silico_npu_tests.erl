-module(silico_npu_tests).

-include_lib("eunit/include/eunit.hrl").

live_host_probe_and_parity_test() ->
    {ok, Snap} = silico_npu:probe(),
    #{vsn := Vsn, probe := Probe, host := Host, devices := Devs} = Snap,
    ?assertEqual(1, Vsn),
    ?assert(lists:member(maps:get(method, Probe), [nif, pure_erlang])),
    ?assert(is_boolean(maps:get(complete, Probe))),
    ?assert(is_list(maps:get(warnings, Probe))),
    ?assert(is_atom(maps:get(os, Host))),
    ?assert(is_atom(maps:get(arch, Host))),
    ?assert(is_list(Devs)),

    %% Snapshot-accepting helpers must return consistent results without re-probing.
    {ok, Devs} = silico_npu:devices(Snap),
    {ok, Caps} = silico_npu:capabilities(Snap),
    ?assertEqual(length(Devs), maps:get(<<"npu.count">>, Caps)),
    ?assert(is_integer(maps:get(<<"npu.ready_count">>, Caps))),
    ?assert(is_integer(maps:get(<<"npu.accessible_count">>, Caps))),
    ?assert(is_list(maps:get(<<"npu.families">>, Caps))),
    ?assert(is_list(maps:get(<<"npu.buses">>, Caps))),
    ?assert(is_list(maps:get(<<"npu.drivers">>, Caps))),
    ?assertEqual(maps:get(complete, Probe), maps:get(<<"npu.probe_complete">>, Caps)),

    {ok, Summary} = silico_npu:format_devices(Snap),
    ?assert(is_binary(Summary)),
    ?assert(binary:match(Summary, <<"Silico.NPU">>) =/= nomatch),

    %% Verify full snapshot parity between nif and pure_erlang when NIF is loaded.
    case silico_npu:nif_loaded() of
        true ->
            {ok, NifSnap} = silico_npu:probe(#{method => nif}),
            {ok, PureSnap} = silico_npu:probe(#{method => pure_erlang}),
            ?assertEqual(maps:get(vsn, NifSnap), maps:get(vsn, PureSnap)),
            ?assertEqual(maps:get(host, NifSnap), maps:get(host, PureSnap)),
            ?assertEqual(maps:get(complete, maps:get(probe, NifSnap)), maps:get(complete, maps:get(probe, PureSnap))),
            ?assertEqual(maps:get(warnings, maps:get(probe, NifSnap)), maps:get(warnings, maps:get(probe, PureSnap))),
            NifDevs = maps:get(devices, NifSnap),
            PureDevs = maps:get(devices, PureSnap),
            ?assertEqual(length(NifDevs), length(PureDevs)),
            lists:foreach(
                fun({D1, D2}) ->
                    %% cur_freq_khz is live DVFS state and may shift between consecutive probes;
                    %% verify presence matches and every other field is byte-for-byte identical.
                    ?assertEqual(maps:is_key(cur_freq_khz, D1), maps:is_key(cur_freq_khz, D2)),
                    ?assertEqual(maps:remove(cur_freq_khz, D1), maps:remove(cur_freq_khz, D2))
                end,
                lists:zip(NifDevs, PureDevs)
            ),
            {ok, NifCaps} = silico_npu:capabilities(NifSnap),
            {ok, PureCaps} = silico_npu:capabilities(PureSnap),
            ?assertEqual(NifCaps, PureCaps);
        false ->
            ok
    end,

    %% Verify OTP 27+ stdlib json:encode/1 compatibility when available.
    case erlang:function_exported(json, encode, 1) of
        true ->
            Encoded = iolist_to_binary(json:encode(Snap)),
            ?assert(byte_size(Encoded) > 20),
            ?assertEqual(nomatch, binary:match(Encoded, <<"undefined">>));
        false ->
            ok
    end.

strict_option_validation_test() ->
    ?assertMatch({error, {unknown_options, [force_refresh]}}, silico_npu:probe(#{force_refresh => true})),
    ?assertMatch({error, {unknown_options, [alpha, zeta]}}, silico_npu:probe(#{zeta => 1, alpha => 2})),
    ?assertMatch({error, {invalid_method, beam}}, silico_npu:probe(#{method => beam})),
    ?assertMatch({error, {invalid_method, bogus}}, silico_npu:probe(#{method => bogus})).

two_phase_deduplication_and_multi_npu_test() ->
    Raw = #{
        os => linux,
        arch => aarch64,
        kernel_release => <<"6.18.0">>,
        complete => true,
        warnings => [],
        raw_devices => [
            %% Phase 1: RK3588 accel0 claiming 3 platform core nodes
            #{
                id => <<"/sys/devices/platform/rknn">>,
                name => <<"accel0">>,
                bus => soc,
                phase => 1,
                driver => <<"rocket">>,
                state => ready,
                device_path => <<"/dev/accel/accel0">>,
                accessible => false,
                cores => 3,
                iommu_groups => [10, 8, 9, 8],
                claimed_paths => [
                    <<"/sys/devices/platform/fdab0000.npu">>,
                    <<"/sys/devices/platform/fdac0000.npu">>,
                    <<"/sys/devices/platform/fdad0000.npu">>
                ],
                details => #{
                    <<"linux.subsystem">> => <<"accel">>,
                    <<"dt.compatible">> => <<"rockchip,rk3588-rknn-core">>,
                    <<"linux.core_nodes">> => [<<"fdad0000.npu">>, <<"fdab0000.npu">>, <<"fdac0000.npu">>]
                }
            },
            %% Phase 1: Hailo-8/8L M.2 bound to hailo driver
            #{
                id => <<"/sys/devices/platform/axi/1000110000.pcie/pci0001:00/0001:00:00.0/0001:01:00.0">>,
                name => <<"hailo0">>,
                bus => pci,
                phase => 1,
                driver => <<"hailo">>,
                driver_version => <<"4.23.0">>,
                state => ready,
                device_path => <<"/dev/hailo0">>,
                accessible => true,
                pci => #{
                    slot => <<"0001:01:00.0">>,
                    vendor_id => 16#1e60,
                    device_id => 16#2864,
                    subsystem_vendor_id => 16#1e60,
                    subsystem_device_id => 16#2864,
                    revision => 1,
                    pci_class => 16#0b4000,
                    current_link_speed_raw => <<"5.0 GT/s PCIe">>,
                    current_link_width => 1,
                    max_link_speed_raw => <<"8.0 GT/s PCIe">>,
                    max_link_width => 4
                },
                iommu_groups => [],
                details => #{<<"linux.subsystem">> => <<"hailo_chardev">>}
            },
            %% Phase 2: Bare PCI scan of the SAME Hailo physical device (must deduplicate!)
            #{
                id => <<"/sys/devices/platform/axi/1000110000.pcie/pci0001:00/0001:00:00.0/0001:01:00.0">>,
                name => <<"0001:01:00.0">>,
                bus => pci,
                phase => 2,
                driver => <<"hailo">>,
                state => unknown,
                pci => #{vendor_id => 16#1e60, device_id => 16#2864},
                details => #{<<"linux.subsystem">> => <<"pci">>}
            },
            %% Phase 2: Driverless/VFIO Coral PCIe card on another slot (must be kept!)
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:01.0/0000:02:00.0">>,
                name => <<"0000:02:00.0">>,
                bus => pci,
                phase => 2,
                driver => <<"vfio-pci">>,
                state => unknown,
                pci => #{
                    slot => <<"0000:02:00.0">>,
                    vendor_id => 16#1ac1,
                    device_id => 16#089a,
                    current_link_speed_raw => <<"5.0 GT/s PCIe">>,
                    current_link_width => 1
                },
                iommu_groups => [4],
                details => #{<<"linux.subsystem">> => <<"pci">>}
            },
            %% Phase 1 merge test: secondary -secure node vs primary fastrpc-cdsp node
            #{
                id => <<"/sys/devices/platform/soc@0/a300000.remoteproc">>,
                name => <<"cdsp">>,
                bus => soc,
                phase => 1,
                driver => <<"qcom_q6v5_pas">>,
                state => ready,
                device_path => <<"/dev/fastrpc-cdsp-secure">>,
                accessible => false,
                details => #{<<"linux.subsystem">> => <<"remoteproc">>, <<"remoteproc.name">> => <<"cdsp">>}
            },
            #{
                id => <<"/sys/devices/platform/soc@0/a300000.remoteproc">>,
                name => <<"cdsp">>,
                bus => soc,
                phase => 1,
                driver => <<"qcom_q6v5_pas">>,
                state => ready,
                device_path => <<"/dev/fastrpc-cdsp">>,
                accessible => true,
                details => #{<<"linux.subsystem">> => <<"remoteproc">>, <<"remoteproc.name">> => <<"cdsp">>}
            }
        ]
    },
    Snap = silico_npu:normalize_raw(Raw, nif),
    Devs = maps:get(devices, Snap),
    ?assertEqual(4, length(Devs)),

    %% Sorted deterministically by canonical physical id
    [Coral, Hailo, Rk, Qcom] = Devs,

    %% Coral VFIO PCIe
    ?assertEqual(<<"Google">>, maps:get(vendor, Coral)),
    ?assertEqual(<<"edge-tpu">>, maps:get(family, Coral)),
    ?assertEqual(<<"vfio-pci">>, maps:get(driver, Coral)),
    ?assertNot(maps:is_key(model, Coral)),
    ?assertNot(maps:is_key(accessible, Coral)),

    %% Hailo deduped, never guesses 8 vs 8L model, integer MT/s speeds
    ?assertEqual(<<"hailo0">>, maps:get(name, Hailo)),
    ?assertEqual(<<"Hailo">>, maps:get(vendor, Hailo)),
    ?assertEqual(<<"hailo-8">>, maps:get(family, Hailo)),
    ?assertNot(maps:is_key(model, Hailo)),
    ?assertEqual(<<"4.23.0">>, maps:get(driver_version, Hailo)),
    ?assertEqual(true, maps:get(accessible, Hailo)),
    HailoPci = maps:get(pci, Hailo),
    ?assertEqual(5000, maps:get(current_link_speed_mts, HailoPci)),
    ?assertEqual(1, maps:get(current_link_width, HailoPci)),
    ?assertEqual(8000, maps:get(max_link_speed_mts, HailoPci)),
    ?assertEqual(4, maps:get(max_link_width, HailoPci)),

    %% RK3588 sorted unique IOMMU groups
    ?assertEqual(<<"Rockchip">>, maps:get(vendor, Rk)),
    ?assertEqual(<<"rknpu">>, maps:get(family, Rk)),
    ?assertEqual(3, maps:get(cores, Rk)),
    ?assertEqual([8, 9, 10], maps:get(iommu_groups, Rk)),
    ?assertEqual(false, maps:get(accessible, Rk)),

    %% Qualcomm cdsp prefers primary /dev/fastrpc-cdsp over -secure
    ?assertEqual(<<"Qualcomm">>, maps:get(vendor, Qcom)),
    ?assertEqual(<<"hexagon">>, maps:get(family, Qcom)),
    ?assertEqual(<<"/dev/fastrpc-cdsp">>, maps:get(device_path, Qcom)),
    ?assertEqual(true, maps:get(accessible, Qcom)),

    %% Capabilities merge cleanly with silico_cpu
    {ok, Caps} = silico_npu:capabilities(Snap),
    ?assertEqual(4, maps:get(<<"npu.count">>, Caps)),
    ?assertEqual(3, maps:get(<<"npu.ready_count">>, Caps)),
    ?assertEqual(2, maps:get(<<"npu.accessible_count">>, Caps)),
    ?assertEqual([<<"edge-tpu">>, <<"hailo-8">>, <<"hexagon">>, <<"rknpu">>], maps:get(<<"npu.families">>, Caps)),
    ?assertEqual([<<"pci">>, <<"soc">>], maps:get(<<"npu.buses">>, Caps)),
    ?assertEqual([<<"hailo">>, <<"qcom_q6v5_pas">>, <<"rocket">>, <<"vfio-pci">>], maps:get(<<"npu.drivers">>, Caps)),
    ?assertEqual(true, maps:get(<<"npu.probe_complete">>, Caps)),
    %% Ensure zero host-key overlap with silico_cpu
    ?assert(lists:all(fun(<<"npu.", _/binary>>) -> true; (_) -> false end, maps:keys(Caps))).

unit_parsers_and_invariants_test() ->
    %% PCI link speed parser
    ?assertEqual(2500, silico_npu_normalize:parse_pci_link_speed_mts(<<"2.5 GT/s PCIe">>)),
    ?assertEqual(5000, silico_npu_normalize:parse_pci_link_speed_mts(<<"5.0 GT/s PCIe">>)),
    ?assertEqual(8000, silico_npu_normalize:parse_pci_link_speed_mts(<<"8.0 GT/s PCIe">>)),
    ?assertEqual(16000, silico_npu_normalize:parse_pci_link_speed_mts(<<"16.0 GT/s PCIe">>)),
    ?assertEqual(32000, silico_npu_normalize:parse_pci_link_speed_mts(<<"32.0 GT/s PCIe">>)),
    ?assertEqual(undefined, silico_npu_normalize:parse_pci_link_speed_mts(<<"Unknown">>)),

    %% USB speed and version parsers
    ?assertEqual(1500000, silico_npu_normalize:parse_usb_speed_bps(<<"1.5">>)),
    ?assertEqual(12000000, silico_npu_normalize:parse_usb_speed_bps(<<"12">>)),
    ?assertEqual(480000000, silico_npu_normalize:parse_usb_speed_bps(<<"480">>)),
    ?assertEqual(5000000000, silico_npu_normalize:parse_usb_speed_bps(<<"5000">>)),
    ?assertEqual(480000000, silico_npu_normalize:parse_usb_speed_bps(480000000)),
    ?assertEqual(16#0210, silico_npu_normalize:parse_usb_version_bcd(<<" 2.10">>)),
    ?assertEqual(16#0320, silico_npu_normalize:parse_usb_version_bcd(<<"3.20">>)),

    %% Strict Qualcomm CDSP remoteproc filter excludes audio/sensor/modem DSPs
    ?assertEqual(true, silico_npu_linux_pure:is_qcom_cdsp_name("cdsp")),
    ?assertEqual(true, silico_npu_linux_pure:is_qcom_cdsp_name("cdsp0")),
    ?assertEqual(true, silico_npu_linux_pure:is_qcom_cdsp_name("cdsp1")),
    ?assertEqual(false, silico_npu_linux_pure:is_qcom_cdsp_name("adsp")),
    ?assertEqual(false, silico_npu_linux_pure:is_qcom_cdsp_name("sdsp")),
    ?assertEqual(false, silico_npu_linux_pure:is_qcom_cdsp_name("slpi")),
    ?assertEqual(false, silico_npu_linux_pure:is_qcom_cdsp_name("mpss")),
    ?assertEqual(false, silico_npu_linux_pure:is_qcom_cdsp_name("cix-dsp-rproc")),
    ?assertEqual(false, silico_npu_linux_pure:is_qcom_cdsp_name("cdsp-audio")),

    %% Invariant: accessible MUST be omitted when device_path is absent, and details rejects non-closed values
    RawInv = #{
        os => macos,
        arch => aarch64,
        raw_devices => [
            #{
                id => <<"IOService:/ane0">>,
                name => <<"ane0">>,
                bus => soc,
                accessible => true,
                state => ready,
                details => #{
                    <<"iokit.class">> => <<"H11ANEIn">>,
                    <<"bad.nested">> => #{a => 1},
                    <<"bad.empty">> => <<>>,
                    <<"good.int">> => 42,
                    <<"good.bool">> => false,
                    <<"good.list">> => [<<"b">>, <<"a">>]
                }
            }
        ]
    },
    [DevInv] = maps:get(devices, silico_npu:normalize_raw(RawInv, nif)),
    ?assertNot(maps:is_key(device_path, DevInv)),
    ?assertNot(maps:is_key(accessible, DevInv)),
    Details = maps:get(details, DevInv),
    ?assertEqual(<<"H11ANEIn">>, maps:get(<<"iokit.class">>, Details)),
    ?assertEqual(42, maps:get(<<"good.int">>, Details)),
    ?assertEqual(false, maps:get(<<"good.bool">>, Details)),
    ?assertEqual([<<"a">>, <<"b">>], maps:get(<<"good.list">>, Details)),
    ?assertNot(maps:is_key(<<"bad.nested">>, Details)),
    ?assertNot(maps:is_key(<<"bad.empty">>, Details)),

    %% Empty or missing raw name must default to <<"unknown">>, never dropped.
    RawEmptyName = #{
        os => linux,
        arch => x86_64,
        raw_devices => [#{name => <<>>, bus => pci, state => unknown}]
    },
    [DevEmptyName] = maps:get(devices, silico_npu:normalize_raw(RawEmptyName, pure_erlang)),
    ?assertEqual(<<"unknown">>, maps:get(name, DevEmptyName)),

    %% Linux sysfs realpath guard must reject targets outside /sys/.
    ?assertEqual(error, silico_npu_linux_pure:resolve_sysfs_realpath(tmp_base_dir())).

cloud_tpu_and_pci_link_sanitization_test() ->
    Raw = #{
        os => linux,
        arch => x86_64,
        kernel_release => <<"6.6.0">>,
        complete => true,
        warnings => [],
        raw_devices => [
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:04.0">>,
                name => <<"accel0">>,
                bus => pci,
                phase => 1,
                driver => <<"accel">>,
                state => ready,
                device_path => <<"/dev/accel0">>,
                accessible => true,
                pci => #{
                    slot => <<"0000:00:04.0">>,
                    vendor_id => 16#1ae0,
                    device_id => 16#0027,
                    subsystem_vendor_id => 16#1ae0,
                    subsystem_device_id => 16#004f,
                    pci_class => 16#ff0000
                },
                iommu_groups => [],
                details => #{<<"linux.subsystem">> => <<"accel">>}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:05.0">>,
                name => <<"0000:00:05.0">>,
                bus => pci,
                phase => 2,
                driver => <<"vfio-pci">>,
                state => ready,
                device_path => <<"/dev/vfio/0">>,
                accessible => true,
                numa_node => 0,
                pci => #{
                    slot => <<"0000:00:05.0">>,
                    vendor_id => 16#1ae0,
                    device_id => 16#0063,
                    subsystem_vendor_id => 16#1ae0,
                    subsystem_device_id => 16#00af,
                    revision => 0,
                    pci_class => 16#ff0000,
                    current_link_speed_raw => <<"Unknown">>,
                    current_link_width => 0,
                    max_link_speed_raw => <<"Unknown">>,
                    max_link_width => 255
                },
                iommu_groups => [0],
                details => #{<<"linux.subsystem">> => <<"pci">>, <<"linux.vfio_device">> => <<"vfio0">>}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:06.0">>,
                name => <<"0000:00:06.0">>,
                bus => pci,
                phase => 2,
                driver => <<"vfio-pci">>,
                state => ready,
                device_path => <<"/dev/vfio/1">>,
                accessible => true,
                pci => #{vendor_id => 16#1ae0, device_id => 16#006f},
                iommu_groups => [1],
                details => #{<<"linux.subsystem">> => <<"pci">>}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:07.0">>,
                name => <<"0000:00:07.0">>,
                bus => pci,
                phase => 2,
                driver => <<"vfio-pci">>,
                state => ready,
                device_path => <<"/dev/vfio/2">>,
                accessible => true,
                pci => #{vendor_id => 16#1ae0, device_id => 16#0076},
                iommu_groups => [2],
                details => #{<<"linux.subsystem">> => <<"pci">>}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:07.1">>,
                name => <<"0000:00:07.1">>,
                bus => pci,
                phase => 2,
                driver => <<"vfio-pci">>,
                state => ready,
                device_path => <<"/dev/vfio/3">>,
                accessible => true,
                pci => #{vendor_id => 16#1ae0, device_id => 16#0076},
                iommu_groups => [3],
                details => #{<<"linux.subsystem">> => <<"pci">>}
            }
        ]
    },
    Snap = silico_npu:normalize_raw(Raw, nif),
    [V3, V5e, V6e, T7a, T7b] = maps:get(devices, Snap),

    ?assertEqual(<<"Google">>, maps:get(vendor, V3)),
    ?assertEqual(<<"cloud-tpu">>, maps:get(family, V3)),
    ?assertEqual(<<"tpu-v3">>, maps:get(model, V3)),
    ?assertEqual(<<"/dev/accel0">>, maps:get(device_path, V3)),

    ?assertEqual(<<"Google">>, maps:get(vendor, V5e)),
    ?assertEqual(<<"cloud-tpu">>, maps:get(family, V5e)),
    ?assertEqual(<<"tpu-v5e">>, maps:get(model, V5e)),
    ?assertEqual(ready, maps:get(state, V5e)),
    ?assertEqual(<<"/dev/vfio/0">>, maps:get(device_path, V5e)),
    ?assertEqual(true, maps:get(accessible, V5e)),
    ?assertEqual([0], maps:get(iommu_groups, V5e)),
    V5ePci = maps:get(pci, V5e),
    ?assertNot(maps:is_key(current_link_speed_mts, V5ePci)),
    ?assertNot(maps:is_key(current_link_width, V5ePci)),
    ?assertNot(maps:is_key(max_link_speed_mts, V5ePci)),
    ?assertNot(maps:is_key(max_link_width, V5ePci)),

    ?assertEqual(<<"tpu-v6e">>, maps:get(model, V6e)),
    ?assertEqual(<<"tpu-7x">>, maps:get(model, T7a)),
    ?assertEqual(<<"tpu-7x">>, maps:get(model, T7b)),
    ?assertEqual(<<"/dev/vfio/3">>, maps:get(device_path, T7b)),

    %% Verify v2/v4/v5p classification, unknown 0x0027 subsys fallback, and PCI link width boundaries.
    RawExtra = #{
        os => linux,
        arch => x86_64,
        raw_devices => [
            #{id => <<"a">>, name => <<"a">>, bus => pci,
              pci => #{vendor_id => 16#1ae0, device_id => 16#0027, subsystem_device_id => 16#004e,
                       current_link_width => 32, max_link_width => 33}},
            #{id => <<"b">>, name => <<"b">>, bus => pci,
              pci => #{vendor_id => 16#1ae0, device_id => 16#005e,
                       current_link_width => -1, max_link_width => 16}},
            #{id => <<"c">>, name => <<"c">>, bus => pci,
              pci => #{vendor_id => 16#1ae0, device_id => 16#0062}},
            #{id => <<"d">>, name => <<"d">>, bus => pci,
              pci => #{vendor_id => 16#1ae0, device_id => 16#0027, subsystem_device_id => 16#9999}}
        ]
    },
    [V2, V4, V5p, VUnk] = maps:get(devices, silico_npu:normalize_raw(RawExtra, pure_erlang)),
    ?assertEqual(<<"tpu-v2">>, maps:get(model, V2)),
    ?assertEqual(32, maps:get(current_link_width, maps:get(pci, V2))),
    ?assertNot(maps:is_key(max_link_width, maps:get(pci, V2))),
    ?assertEqual(<<"tpu-v4">>, maps:get(model, V4)),
    ?assertNot(maps:is_key(current_link_width, maps:get(pci, V4))),
    ?assertEqual(16, maps:get(max_link_width, maps:get(pci, V4))),
    ?assertEqual(<<"tpu-v5p">>, maps:get(model, V5p)),
    ?assertEqual(<<"cloud-tpu">>, maps:get(family, VUnk)),
    ?assertNot(maps:is_key(model, VUnk)),

    %% Verify PCI allowlist rejects non-TPU 0x1ae0 devices (NVMe, gVNIC, unknown 0x0027 subsys)
    %% and accepts valid Cloud TPU IDs (including ASCII-quoted CFData byte encodings in ioreg).
    TpuIoregBin = <<
        "+-o Root  <class IORegistryEntry, id 0x100000100, retain 33>\n"
        "  +-o pci-nvme@0  <class IOPCIDevice, id 0x100000601, registered, matched, active>\n"
        "      {\n"
        "        \"vendor-id\" = <e01a0000>\n"
        "        \"device-id\" = <1f000000>\n"
        "        \"class-code\" = <02080100>\n"
        "      }\n"
        "  +-o pci-gvnic@1  <class IOPCIDevice, id 0x100000602, registered, matched, active>\n"
        "      {\n"
        "        \"vendor-id\" = <e01a0000>\n"
        "        \"device-id\" = <\"B\">\n"
        "        \"class-code\" = <00000200>\n"
        "      }\n"
        "  +-o pci-bad-subsys@2  <class IOPCIDevice, id 0x100000603, registered, matched, active>\n"
        "      {\n"
        "        \"vendor-id\" = <e01a0000>\n"
        "        \"device-id\" = <\"'\">\n"
        "        \"subsystem-id\" = <99990000>\n"
        "        \"class-code\" = <0000ff00>\n"
        "      }\n"
        "  +-o pci-no-subsys@3  <class IOPCIDevice, id 0x100000604, registered, matched, active>\n"
        "      {\n"
        "        \"vendor-id\" = <e01a0000>\n"
        "        \"device-id\" = <\"'\">\n"
        "        \"class-code\" = <0000ff00>\n"
        "      }\n"
        "  +-o pci-tpu-v2@4  <class IOPCIDevice, id 0x100000605, registered, matched, active>\n"
        "      {\n"
        "        \"vendor-id\" = <e01a0000>\n"
        "        \"device-id\" = <\"'\">\n"
        "        \"subsystem-id\" = <\"N\">\n"
        "        \"class-code\" = <0000ff00>\n"
        "      }\n"
        "  +-o pci-tpu-v5e@5  <class IOPCIDevice, id 0x100000606, registered, matched, active>\n"
        "      {\n"
        "        \"vendor-id\" = <e01a0000>\n"
        "        \"device-id\" = <\"c\">\n"
        "        \"class-code\" = <0000ff00>\n"
        "      }\n"
    >>,
    ParsedTpus = silico_npu_darwin_pure:parse_ioreg_pci(TpuIoregBin),
    ?assertEqual(2, length(ParsedTpus)),
    [NormTpuV2, NormTpuV5e] = maps:get(devices, silico_npu:normalize_raw(#{
        os => macos, arch => aarch64, raw_devices => ParsedTpus
    }, pure_erlang)),
    ?assertEqual(<<"tpu-v2">>, maps:get(model, NormTpuV2)),
    ?assertEqual(<<"tpu-v5e">>, maps:get(model, NormTpuV5e)),

    {ok, Summary} = silico_npu:format_devices(Snap),
    ?assert(binary:match(Summary, <<"Google / cloud-tpu (tpu-v5e)">>) =/= nomatch).

upstream_accel_vendor_ids_and_drivers_test() ->
    %% Verify upstream PCI IDs, Tenstorrent, Hailo v5, Movidius NCS1, real Axelera Metis IDs,
    %% rejection of invalid 0x1f9d:0x0100, and driver classifications.
    Raw = #{
        os => linux,
        arch => x86_64,
        raw_devices => [
            #{id => <<"01">>, name => <<"accel0">>, bus => pci, phase => 1, driver => <<"intel_vpu">>,
              state => ready, device_path => <<"/dev/accel/accel0">>, accessible => true,
              min_freq_khz => 400000, max_freq_khz => 1950000,
              pci => #{vendor_id => 16#8086, device_id => 16#fd3e}},
            #{id => <<"02">>, name => <<"accel1">>, bus => pci, phase => 1, driver => <<"intel_vpu">>,
              state => ready, pci => #{vendor_id => 16#8086, device_id => 16#d71d}},
            #{id => <<"03">>, name => <<"accel2">>, bus => pci, phase => 1, driver => <<"amdxdna">>,
              state => ready, pci => #{vendor_id => 16#1022, device_id => 16#17f2}},
            #{id => <<"04">>, name => <<"accel3">>, bus => pci, phase => 1, driver => <<"qaic">>,
              state => ready, pci => #{vendor_id => 16#17cb, device_id => 16#a110}},
            #{id => <<"05">>, name => <<"hl0">>, bus => pci, phase => 1, driver => <<"habanalabs">>,
              state => ready, device_path => <<"/dev/hl0">>, accessible => true,
              pci => #{vendor_id => 16#1da3, device_id => 16#0001}},
            #{id => <<"06">>, name => <<"accel4">>, bus => pci, phase => 1, driver => <<"habanalabs">>,
              state => ready, pci => #{vendor_id => 16#1da3, device_id => 16#1061}},
            #{id => <<"07">>, name => <<"h1x-0">>, bus => pci, phase => 1, driver => <<"hailo1x">>,
              state => ready, device_path => <<"/dev/h1x-0">>, accessible => true,
              pci => #{vendor_id => 16#1e60, device_id => 16#43a2}},
            #{id => <<"08">>, name => <<"metis-0:1:0">>, bus => pci, phase => 1, driver => <<"axl">>,
              state => ready, device_path => <<"/dev/metis-0:1:0">>, accessible => true,
              pci => #{vendor_id => 16#1f9d, device_id => 16#1100}},
            #{id => <<"09">>, name => <<"tenstorrent!0">>, bus => pci, phase => 1, driver => <<"tenstorrent">>,
              state => ready, device_path => <<"/dev/tenstorrent/0">>, accessible => true,
              pci => #{vendor_id => 16#1e52, device_id => 16#401e}},
            #{id => <<"10">>, name => <<"tenstorrent!1">>, bus => pci, phase => 1, driver => <<"tenstorrent">>,
              state => ready, device_path => <<"/dev/tenstorrent/1">>, accessible => true,
              pci => #{vendor_id => 16#1e52, device_id => 16#b140}},
            #{id => <<"11">>, name => <<"memx0">>, bus => pci, phase => 1, driver => <<"memx_cascade_plus_pcie">>,
              state => ready, device_path => <<"/dev/memx0">>, accessible => true,
              pci => #{vendor_id => 16#1fe9, device_id => 16#0101}},
            #{id => <<"12">>, name => <<"1-2">>, bus => usb, phase => 2,
              usb => #{vendor_id => 16#03e7, product_id => 16#2150}},
            #{id => <<"13">>, name => <<"renderD129">>, bus => soc, phase => 1, driver => <<"RKNPU">>,
              state => ready, device_path => <<"/dev/dri/renderD129">>, accessible => true,
              details => #{<<"linux.subsystem">> => <<"drm">>}},
            #{id => <<"14">>, name => <<"other">>, bus => soc, phase => 1,
              state => ready, details => #{<<"linux.subsystem">> => <<"accel">>, <<"dt.compatible">> => <<"qcom,unrelated">>}}
        ]
    },
    Devs = maps:get(devices, silico_npu:normalize_raw(Raw, nif)),
    ById = maps:from_list([{maps:get(id, D), D} || D <- Devs]),
    ?assertEqual(<<"intel-npu">>, maps:get(family, maps:get(<<"01">>, ById))),
    ?assertEqual(1950000, maps:get(max_freq_khz, maps:get(<<"01">>, ById))),
    ?assertEqual(<<"intel-npu">>, maps:get(family, maps:get(<<"02">>, ById))),
    ?assertEqual(<<"amd-xdna">>, maps:get(family, maps:get(<<"03">>, ById))),
    ?assertEqual(<<"qualcomm-ai">>, maps:get(family, maps:get(<<"04">>, ById))),
    ?assertEqual(<<"habana">>, maps:get(family, maps:get(<<"05">>, ById))),
    ?assertEqual(<<"goya">>, maps:get(model, maps:get(<<"05">>, ById))),
    ?assertEqual(<<"gaudi">>, maps:get(family, maps:get(<<"06">>, ById))),
    ?assertEqual(<<"hailo-15">>, maps:get(family, maps:get(<<"07">>, ById))),
    ?assertEqual(<<"metis">>, maps:get(family, maps:get(<<"08">>, ById))),
    ?assertEqual(<<"Axelera">>, maps:get(vendor, maps:get(<<"08">>, ById))),
    ?assertEqual(<<"wormhole">>, maps:get(family, maps:get(<<"09">>, ById))),
    ?assertEqual(<<"Tenstorrent">>, maps:get(vendor, maps:get(<<"09">>, ById))),
    ?assertEqual(<<"blackhole">>, maps:get(family, maps:get(<<"10">>, ById))),
    ?assertEqual(<<"memryx">>, maps:get(family, maps:get(<<"11">>, ById))),
    ?assertEqual(<<"movidius">>, maps:get(family, maps:get(<<"12">>, ById))),
    ?assertEqual(needs_firmware, maps:get(state, maps:get(<<"12">>, ById))),
    ?assertEqual(<<"rknpu">>, maps:get(family, maps:get(<<"13">>, ById))),
    %% Non-remoteproc qcom,* compatible must NOT be misclassified as hexagon.
    ?assertNot(maps:is_key(family, maps:get(<<"14">>, ById))),

    %% Verify PCI allowlist rejects 0x1f9d:0x0100 and accepts real Axelera (0x1100) + Tenstorrent (0x401e)
    %% plus 1-byte revision-id CFData parsing.
    AllowIoreg = <<
        "+-o Root  <class IORegistryEntry, id 0x100000100>\n"
        "  +-o pci-invalid-axelera@0  <class IOPCIDevice, id 0x100000701>\n"
        "      {\n"
        "        \"vendor-id\" = <9d1f0000>\n"
        "        \"device-id\" = <00010000>\n"
        "        \"class-code\" = <00001200>\n"
        "      }\n"
        "  +-o pci-metis@1  <class IOPCIDevice, id 0x100000702>\n"
        "      {\n"
        "        \"vendor-id\" = <9d1f0000>\n"
        "        \"device-id\" = <00110000>\n"
        "        \"revision-id\" = <02>\n"
        "        \"class-code\" = <00001200>\n"
        "      }\n"
        "  +-o pci-tt@2  <class IOPCIDevice, id 0x100000703>\n"
        "      {\n"
        "        \"vendor-id\" = <521e0000>\n"
        "        \"device-id\" = <1e400000>\n"
        "        \"class-code\" = <00001200>\n"
        "      }\n"
    >>,
    ParsedAllow = silico_npu_darwin_pure:parse_ioreg_pci(AllowIoreg),
    ?assertEqual(2, length(ParsedAllow)),
    [NormMetis, NormTt] = maps:get(devices, silico_npu:normalize_raw(#{
        os => macos, arch => aarch64, raw_devices => ParsedAllow
    }, pure_erlang)),
    ?assertEqual(<<"metis">>, maps:get(family, NormMetis)),
    ?assertEqual(2, maps:get(revision, maps:get(pci, NormMetis))),
    ?assertEqual(<<"wormhole">>, maps:get(family, NormTt)).

nested_symlink_realpath_test() ->
    %% Mirrors Linux /sys/class/hailo_chardev/hailo0/device where BOTH hailo0 and device are symlinks.
    TmpRoot = filename:join(tmp_base_dir(), "silico_npu_symlink_" ++ integer_to_list(erlang:unique_integer([positive]))),
    PhysDev = filename:join([TmpRoot, "devices", "pci", "0001:01:00.0"]),
    ClassNode = filename:join([PhysDev, "hailo_chardev", "hailo0"]),
    ClassDir = filename:join([TmpRoot, "class", "hailo_chardev"]),
    ok = filelib:ensure_dir(filename:join(ClassNode, "x")),
    ok = filelib:ensure_dir(filename:join(ClassDir, "x")),
    try
        ok = file:make_symlink("../../devices/pci/0001:01:00.0/hailo_chardev/hailo0",
                               filename:join(ClassDir, "hailo0")),
        ok = file:make_symlink("../../../0001:01:00.0",
                               filename:join(ClassNode, "device")),
        {ok, Expected} = silico_npu_linux_pure:resolve_realpath(PhysDev),
        ?assertEqual({ok, Expected},
                     silico_npu_linux_pure:resolve_realpath(filename:join([ClassDir, "hailo0", "device"])))
    after
        _ = file:del_dir_r(TmpRoot)
    end.

darwin_pure_ioreg_parsers_test() ->
    %% 1. pmgr ANE frequency parser (Hz table + rejects descending period table)
    PdEntry = <<8:8, 0:8, 0:8, 8:8, 0:32, 0:32, "ANE", 0:104>>,
    Vs8Entry = <<396000000:32/unsigned-little, 16#ffffffff:32/unsigned-little,
                 2172000000:32/unsigned-little, 16#ffffffff:32/unsigned-little>>,
    PmgrBin = iolist_to_binary([
        "  | \"perf-domains\" = <", to_hex(PdEntry), ">\n",
        "  | \"voltage-states8\" = <", to_hex(Vs8Entry), ">\n"
    ]),
    ?assertEqual({396000, 2172000, <<"voltage-states8">>},
                 silico_npu_darwin_pure:parse_ioreg_pmgr_ane_freq(PmgrBin)),

    %% 2. H11ANEIn ioreg -t ancestor chain + parent name & dt.compatible
    AneTreeBin = <<
        "+-o Root  <class IORegistryEntry, id 0x100000100, retain 33>\n"
        "  +-o HostPlatform  <class IOPlatformExpertDevice, id 0x100000200, registered, matched, active>\n"
        "    +-o AppleARMPE  <class AppleARMPE, id 0x100000210, registered, matched, active>\n"
        "      +-o arm-io@10F00000  <class IOPlatformDevice, id 0x100000220, registered, matched, active>\n"
        "        +-o ApplePlatformIO  <class ApplePlatformIO, id 0x100000230, registered, matched, active>\n"
        "          +-o ane0@6A000000  <class AppleARMIODevice, id 0x100000300, registered, matched, active>\n"
        "            +-o H11ANE  <class H11ANEIn, id 0x100000301, registered, matched, active>\n"
        "                {\n"
        "                  \"CFBundleIdentifier\" = \"com.apple.driver.AppleH16ANEInterface\"\n"
        "                  \"IONameMatched\" = \"ane,t8132exclave\"\n"
        "                  \"FirmwareLoaded\" = Yes\n"
        "                  \"DeviceProperties\" = {\"ANEDevicePropertyNumANECores\"=16,\"ANEDevicePropertyTypeANEArchitectureTypeStr\"=\"h17\",\"ANEDevicePropertyANEVersion\"=224}\n"
        "                }\n"
    >>,
    AneParentBin = <<
        "+-o ane0@6A000000  <class AppleARMIODevice, id 0x100000300, registered, matched, active>\n"
        "    {\n"
        "      \"name\" = <\"ane0\">\n"
        "      \"compatible\" = <\"ane,t8132exclave\",\"ane,fallback\">\n"
        "    }\n"
    >>,
    ParentMap = silico_npu_darwin_pure:parse_ioreg_ane_parents(AneParentBin),
    [AneDev] = silico_npu_darwin_pure:parse_ioreg_ane(AneTreeBin, {396000, 2172000, <<"voltage-states8">>}, ParentMap),
    ?assertEqual(<<"IOService:/AppleARMPE/arm-io@10F00000/ApplePlatformIO/ane0@6A000000/H11ANE">>, maps:get(id, AneDev)),
    ?assertEqual(<<"ane0">>, maps:get(name, AneDev)),
    ?assertEqual(<<"ane,t8132exclave">>, maps:get(<<"dt.compatible">>, maps:get(details, AneDev))),
    ?assertEqual(16, maps:get(cores, AneDev)),
    ?assertEqual(<<"h17">>, maps:get(architecture, AneDev)),
    ?assertEqual(ready, maps:get(state, AneDev)),
    ?assertEqual(396000, maps:get(min_freq_khz, AneDev)),
    ?assertEqual(2172000, maps:get(max_freq_khz, AneDev)),

    %% 3. Coral USB bootloader (1a6e:089a) under nested IOUSBHostDevice hub ancestor
    UsbBin = <<
        "+-o Root  <class IORegistryEntry, id 0x100000100>\n"
        "  +-o HostPlatform  <class IOPlatformExpertDevice, id 0x100000200>\n"
        "    +-o AppleARMPE  <class AppleARMPE, id 0x100000210>\n"
        "      +-o USB2.0 Hub@10300000  <class IOUSBHostDevice, id 0x100000400>\n"
        "        +-o usb2-hub-port4@10340000  <class AppleUSB20HubPort, id 0x100000401>\n"
        "          +-o IOUSBHostDevice@10340000  <class IOUSBHostDevice, id 0x100000402>\n"
        "              {\n"
        "                \"idVendor\" = 6766\n"
        "                \"idProduct\" = 2202\n"
        "                \"bcdDevice\" = 256\n"
        "                \"bcdUSB\" = 528\n"
        "                \"USB Address\" = 6\n"
        "                \"locationID\" = 271843328\n"
        "                \"UsbLinkSpeed\" = 480000000\n"
        "              }\n"
        "+-o Root  <class IORegistryEntry, id 0x100000100>\n"
        "  +-o HostPlatform  <class IOPlatformExpertDevice, id 0x100000200>\n"
        "    +-o AppleARMPE  <class AppleARMPE, id 0x100000210>\n"
        "      +-o AppleUSBHub@10100000  <class IOUSBHostDevice, id 0x100000403>\n"
        "          {\n"
        "            \"idVendor\" = 1452\n"
        "            \"idProduct\" = 32782\n"
        "          }\n"
    >>,
    [CoralRaw] = silico_npu_darwin_pure:parse_ioreg_usb(UsbBin),
    SnapUsb = silico_npu:normalize_raw(#{os => macos, arch => aarch64, raw_devices => [CoralRaw]}, pure_erlang),
    [CoralNorm] = maps:get(devices, SnapUsb),
    ?assertEqual(<<"IOService:/AppleARMPE/USB2.0 Hub@10300000/usb2-hub-port4@10340000/IOUSBHostDevice@10340000">>,
                 maps:get(id, CoralNorm)),
    ?assertEqual(<<"IOUSBHostDevice@10340000">>, maps:get(name, CoralNorm)),
    ?assertEqual(<<"Google">>, maps:get(vendor, CoralNorm)),
    ?assertEqual(<<"edge-tpu">>, maps:get(family, CoralNorm)),
    ?assertEqual(<<"usb-accelerator">>, maps:get(model, CoralNorm)),
    ?assertEqual(needs_firmware, maps:get(state, CoralNorm)),
    ?assertEqual(480000000, maps:get(speed_bps, maps:get(usb, CoralNorm))),

    %% 3b. Sign-extended 64-bit ioreg locationID (bit 31 set in SInt32 -> 0xffffffff80200000)
    %%     must mask to 32-bit 0x80200000 to match C NIF cf_to_u64.
    UsbHighLocBin = <<
        "+-o Root  <class IORegistryEntry, id 0x100000100>\n"
        "  +-o HostPlatform  <class IOPlatformExpertDevice, id 0x100000200>\n"
        "    +-o AppleARMPE  <class AppleARMPE, id 0x100000210>\n"
        "      +-o IOUSBHostDevice@80200000  <class IOUSBHostDevice, id 0x100000404>\n"
        "          {\n"
        "            \"idVendor\" = 6353\n"
        "            \"idProduct\" = 37634\n"
        "            \"locationID\" = 18446744071564165120\n"
        "            \"UsbLinkSpeed\" = 5000000000\n"
        "          }\n"
    >>,
    [CoralHighLoc] = silico_npu_darwin_pure:parse_ioreg_usb(UsbHighLocBin),
    ?assertEqual(16#80200000, maps:get(location_id, maps:get(usb, CoralHighLoc))),

    %% 4. PCI ioreg -t parser: ASCII-encoded CFData (<"d("> = 0x2864 Hailo-8, <">d"> = 0x643e Intel NPU, <"M"> = 0x004d),
    %%    bare name stripping (@0 removed), ancestor IOPCIDevice skipping, and PCI bridge exclusion.
    ?assertEqual(16#004d, silico_npu_darwin_pure:extract_le_data_prop(<<"\"x\" = <\"M\">\n">>, <<"x">>, 2)),
    ?assertEqual(16#2864, silico_npu_darwin_pure:extract_le_data_prop(<<"\"device-id\" = <\"d(\">\n">>, <<"device-id">>, 2)),
    ?assertEqual(16#643e, silico_npu_darwin_pure:extract_le_data_prop(<<"\"device-id\" = <\">d\">\n">>, <<"device-id">>, 2)),
    PciBin = <<
        "+-o Root  <class IORegistryEntry, id 0x100000100>\n"
        "  +-o HostPlatform  <class IOPlatformExpertDevice, id 0x100000200>\n"
        "    +-o AppleARMPE  <class AppleARMPE, id 0x100000210>\n"
        "      +-o pci-bridge0@0  <class IOPCIDevice, id 0x100000500>\n"
        "        +-o IOPP  <class ApplePCIEHostBridge, id 0x100000501>\n"
        "          +-o pci1e60,2864@0  <class IOPCIDevice, id 0x100000502>\n"
        "              {\n"
        "                \"vendor-id\" = <601e0000>\n"
        "                \"device-id\" = <\"d(\">\n"
        "                \"subsystem-vendor-id\" = <601e0000>\n"
        "                \"subsystem-id\" = <\"d(\">\n"
        "                \"revision-id\" = <01000000>\n"
        "                \"class-code\" = <00400b00>\n"
        "              }\n"
        "+-o Root  <class IORegistryEntry, id 0x100000100>\n"
        "  +-o HostPlatform  <class IOPlatformExpertDevice, id 0x100000200>\n"
        "    +-o AppleARMPE  <class AppleARMPE, id 0x100000210>\n"
        "      +-o intel-npu@b  <class IOPCIDevice, id 0x100000503>\n"
        "          {\n"
        "            \"vendor-id\" = <86800000>\n"
        "            \"device-id\" = <\">d\">\n"
        "            \"class-code\" = <00800b00>\n"
        "          }\n"
        "+-o Root  <class IORegistryEntry, id 0x100000100>\n"
        "  +-o HostPlatform  <class IOPlatformExpertDevice, id 0x100000200>\n"
        "    +-o AppleARMPE  <class AppleARMPE, id 0x100000210>\n"
        "      +-o fake-bridge@1  <class IOPCIDevice, id 0x100000504>\n"
        "          {\n"
        "            \"vendor-id\" = <601e0000>\n"
        "            \"device-id\" = <\"d(\">\n"
        "            \"class-code\" = <00040600>\n"
        "          }\n"
    >>,
    PciDevs = silico_npu_darwin_pure:parse_ioreg_pci(PciBin),
    ?assertEqual(2, length(PciDevs)),
    SnapPci = silico_npu:normalize_raw(#{os => macos, arch => aarch64, raw_devices => PciDevs}, pure_erlang),
    [IntelPci, HailoPci] = maps:get(devices, SnapPci),
    ?assertEqual(<<"IOService:/AppleARMPE/intel-npu@b">>, maps:get(id, IntelPci)),
    ?assertEqual(<<"intel-npu">>, maps:get(name, IntelPci)),
    ?assertEqual(<<"Intel">>, maps:get(vendor, IntelPci)),
    ?assertEqual(<<"intel-npu">>, maps:get(family, IntelPci)),
    ?assertEqual(16#643e, maps:get(device_id, maps:get(pci, IntelPci))),
    ?assertEqual(<<"IOService:/AppleARMPE/pci-bridge0@0/IOPP/pci1e60,2864@0">>, maps:get(id, HailoPci)),
    ?assertEqual(<<"pci1e60,2864">>, maps:get(name, HailoPci)),
    ?assertEqual(<<"Hailo">>, maps:get(vendor, HailoPci)),
    ?assertEqual(<<"hailo-8">>, maps:get(family, HailoPci)),
    ?assertEqual(16#2864, maps:get(device_id, maps:get(pci, HailoPci))).

darwin_pure_ane_rtbuddy_parent_naming_test() ->
    %% H11ANEIn devices under RTBuddyService wrappers lacking DT "name"/"compatible"
    %% properties must resolve each service's own entry name rather than "RTBuddyService".
    AneTreeBin = <<
        "+-o Root  <class IORegistryEntry, id 0x100000100>\n"
        "  +-o HostPlatform  <class IOPlatformExpertDevice, id 0x100000200>\n"
        "    +-o AppleARMPE  <class AppleARMPE, id 0x100000210>\n"
        "      +-o ane@11000000  <class AppleARMIODevice, id 0x100000300>\n"
        "        +-o RTBuddy(ANE)  <class RTBuddy, id 0x100000320>\n"
        "          +-o RTBuddyService  <class RTBuddyService, id 0x100000330>\n"
        "            +-o H11ANE  <class H11ANEIn, id 0x100000340>\n"
        "                {\n"
        "                  \"CFBundleIdentifier\" = \"com.apple.driver.AppleH16ANEInterface\"\n"
        "                  \"IOProviderClass\" = \"RTBuddyService\"\n"
        "                  \"DeviceProperties\" = {\"ANEDevicePropertyNumANECores\"=16,\"ANEDevicePropertyTypeANEArchitectureTypeStr\"=\"h17\",\"ANEDevicePropertyBondedModeSupported\"=1}\n"
        "                }\n"
        "+-o Root  <class IORegistryEntry, id 0x100000100>\n"
        "  +-o HostPlatform  <class IOPlatformExpertDevice, id 0x100000200>\n"
        "    +-o AppleARMPE  <class AppleARMPE, id 0x100000210>\n"
        "      +-o ane1@21000000  <class AppleARMIODevice, id 0x100000400>\n"
        "        +-o RTBuddy(ANE1)  <class RTBuddy, id 0x100000420>\n"
        "          +-o RTBuddyService  <class RTBuddyService, id 0x100000430>\n"
        "            +-o H11ANE1  <class H11ANEIn, id 0x100000440>\n"
        "                {\n"
        "                  \"CFBundleIdentifier\" = \"com.apple.driver.AppleH16ANEInterface\"\n"
        "                  \"IOProviderClass\" = \"RTBuddyService\"\n"
        "                  \"DeviceProperties\" = {\"ANEDevicePropertyNumANECores\"=16,\"ANEDevicePropertyTypeANEArchitectureTypeStr\"=\"h17\",\"ANEDevicePropertyBondedModeSupported\"=1}\n"
        "                }\n"
    >>,
    ParentBin = <<
        "+-o RTBuddyService  <class RTBuddyService, id 0x100000330>\n"
        "    {\n      \"IOClass\" = \"RTBuddyService\"\n      \"role\" = \"ANE\"\n    }\n"
        "+-o RTBuddyService  <class RTBuddyService, id 0x100000430>\n"
        "    {\n      \"IOClass\" = \"RTBuddyService\"\n      \"role\" = \"ANE1\"\n    }\n"
    >>,
    ParentMap = silico_npu_darwin_pure:parse_ioreg_ane_parents(ParentBin),
    RawDevs = silico_npu_darwin_pure:parse_ioreg_ane(AneTreeBin, undefined, ParentMap),
    ?assertEqual([<<"H11ANE">>, <<"H11ANE1">>], [maps:get(name, D) || D <- RawDevs]),
    ?assertEqual([<<"H11ANE">>, <<"H11ANE1">>],
                 [maps:get(name, D) || D <- silico_npu_darwin_pure:parse_ioreg_ane(AneTreeBin, undefined)]),
    [D0, D1] = RawDevs,
    ?assertNot(maps:is_key(<<"dt.compatible">>, maps:get(details, D0))),
    ?assertEqual(true, maps:get(<<"iokit.bonded_mode_supported">>, maps:get(details, D0))),
    ?assertEqual({16, 16}, {maps:get(cores, D0), maps:get(cores, D1)}),
    Snap = silico_npu:normalize_raw(#{os => macos, arch => aarch64, raw_devices => RawDevs}, pure_erlang),
    ?assertEqual([<<"H11ANE1">>, <<"H11ANE">>], [maps:get(name, D) || D <- maps:get(devices, Snap)]).

nif_disable_precedence_test() ->
    ?assertEqual(false, silico_npu_nif:resolve_nif_disabled(#{}, true)),
    ?assertEqual(true, silico_npu_nif:resolve_nif_disabled(#{}, false)),
    ?assertEqual(true, silico_npu_nif:resolve_nif_disabled(#{mix_target => "wasm32"}, true)),
    ?assertEqual(false, silico_npu_nif:resolve_nif_disabled(#{no_nif => "0", mix_target => "wasm"}, false)),
    ?assertEqual(true, silico_npu_nif:resolve_nif_disabled(#{no_nif => "1"}, true)),
    ?assertEqual(false, silico_npu_nif:resolve_nif_disabled(#{no_nif => "0", pure_erlang => "1"}, false)),
    ?assertEqual(true, silico_npu_nif:resolve_nif_disabled(#{pure_erlang => "yes"}, true)).

allowlist_source_and_normalizer_parity_test() ->
    %% Negative controls for known non-NPU / bridge / invalid IDs
    ?assertEqual(false, silico_npu_ids:is_known_npu_pci(16#1d87, 16#3588, 0)),
    ?assertEqual(false, silico_npu_ids:is_known_npu_pci(16#1b21, 16#1182, 16#118f)),
    ?assertEqual(false, silico_npu_ids:is_known_npu_pci(16#1556, 16#1111, 0)),
    ?assertEqual(false, silico_npu_ids:is_known_npu_pci(16#1ae0, 16#001f, 0)),
    ?assertEqual(false, silico_npu_ids:is_known_npu_pci(16#1ae0, 16#0027, 16#9999)),
    ?assertEqual(false, silico_npu_ids:is_known_npu_pci(16#1ae0, 16#0027, undefined)),
    ?assertEqual(false, silico_npu_ids:is_known_npu_pci(16#1f9d, 16#0100, 0)),
    ?assertEqual(false, silico_npu_ids:is_known_npu_usb(16#05ac, 16#8006)),

    CPath = filename:join(["c_src", "silico_npu_nif.c"]),
    IdsPath = filename:join(["src", "silico_npu_ids.erl"]),
    NormPath = filename:join(["src", "silico_npu_normalize.erl"]),
    LinuxPath = filename:join(["src", "silico_npu_linux_pure.erl"]),
    DarwinPath = filename:join(["src", "silico_npu_darwin_pure.erl"]),
    case lists:all(fun filelib:is_regular/1, [CPath, IdsPath, NormPath, LinuxPath, DarwinPath]) of
        false ->
            ok;
        true ->
            {ok, CBin} = file:read_file(CPath),
            {ok, IdsBin} = file:read_file(IdsPath),
            {ok, NormBin} = file:read_file(NormPath),
            {ok, LinuxBin} = file:read_file(LinuxPath),
            {ok, DarwinBin} = file:read_file(DarwinPath),

            %% Ensure neither pure backend keeps a local duplicate allowlist.
            ?assertEqual(nomatch, re:run(LinuxBin, <<"^is_known_npu_(usb|pci)\\(">>, [multiline])),
            ?assertEqual(nomatch, re:run(DarwinBin, <<"^is_known_npu_(usb|pci)\\(">>, [multiline])),

            CUsb = extract_c_usb_ids(CBin),
            ErlUsb = extract_erl_usb_ids(IdsBin),
            NormUsb = extract_norm_usb_ids(NormBin),
            ?assert(length(CUsb) >= 6),
            ?assertEqual(CUsb, ErlUsb),
            ?assertEqual(ErlUsb, NormUsb),

            CPci = extract_c_pci_ids(CBin),
            ErlPci = extract_erl_pci_ids(IdsBin),
            ?assert(length(CPci) >= 40),
            ?assertEqual(CPci, ErlPci),

            %% Every allowlisted USB ID must be accepted by silico_npu_ids and classified by normalizer.
            lists:foreach(
                fun({Vid, Pid}) ->
                    ?assertEqual(true, silico_npu_ids:is_known_npu_usb(Vid, Pid)),
                    #{devices := [Dev]} = silico_npu:normalize_raw(#{
                        os => linux,
                        arch => x86_64,
                        raw_devices => [#{id => <<"u">>, name => <<"u">>, bus => usb,
                                          usb => #{vendor_id => Vid, product_id => Pid}}]
                    }, pure_erlang),
                    ?assert(is_binary(maps:get(vendor, Dev, undefined))),
                    ?assert(is_binary(maps:get(family, Dev, undefined)))
                end,
                ErlUsb
            ),

            %% Every allowlisted PCI ID must be accepted by silico_npu_ids and classified by normalizer.
            lists:foreach(
                fun({Vid, Did, Sdid}) ->
                    TestSdid = case Sdid of any -> 0; S -> S end,
                    ?assertEqual(true, silico_npu_ids:is_known_npu_pci(Vid, Did, TestSdid)),
                    PciMap0 = #{vendor_id => Vid, device_id => Did},
                    PciMap = case Sdid of any -> PciMap0; S2 -> PciMap0#{subsystem_device_id => S2} end,
                    #{devices := [Dev]} = silico_npu:normalize_raw(#{
                        os => linux,
                        arch => x86_64,
                        raw_devices => [#{id => <<"p">>, name => <<"p">>, bus => pci, pci => PciMap}]
                    }, pure_erlang),
                    ?assert(is_binary(maps:get(vendor, Dev, undefined))),
                    ?assert(is_binary(maps:get(family, Dev, undefined)))
                end,
                ErlPci
            ),

            %% Every explicit PCI {Vid, Did} in silico_npu_normalize:classify_by_pci must be allowlisted.
            NormPci = extract_norm_pci_ids(NormBin),
            ?assert(length(NormPci) >= 30),
            lists:foreach(
                fun({Vid, Did, Sdid}) ->
                    ?assertEqual(true, silico_npu_ids:is_known_npu_pci(Vid, Did, Sdid))
                end,
                NormPci
            )
    end.

dual_coral_pcie_switch_regression_test() ->
    %% Sanitized RISC-V JH7110 + Dual Edge TPU (G650-06076-01) PCIe topology:
    %% 2x PLDA root ports (1556:1111) + 1x VIA xHCI (1106:3483) + 3x ASM1182e bridges (1b21:1182)
    %% + 2x unbound Coral Edge TPU ASICs (1ac1:089a) behind downstream switch ports.
    Fixtures = [
        {"0000:00:00.0", "0x1556", "0x1111", "0x0000", "0x0000", "0x060400", "0x02", "-1",
         "/sys/devices/platform/soc/940000000.pcie/pci0000:00/0000:00:00.0"},
        {"0000:01:00.0", "0x1106", "0x3483", "0x1106", "0x3483", "0x0c0330", "0x01", "-1",
         "/sys/devices/platform/soc/940000000.pcie/pci0000:00/0000:00:00.0/0000:01:00.0"},
        {"0001:00:00.0", "0x1556", "0x1111", "0x0000", "0x0000", "0x060400", "0x02", "-1",
         "/sys/devices/platform/soc/9c0000000.pcie/pci0001:00/0001:00:00.0"},
        {"0001:01:00.0", "0x1b21", "0x1182", "0x1b21", "0x118f", "0x060400", "0x00", "-1",
         "/sys/devices/platform/soc/9c0000000.pcie/pci0001:00/0001:00:00.0/0001:01:00.0"},
        {"0001:02:03.0", "0x1b21", "0x1182", "0x1b21", "0x118f", "0x060400", "0x00", "-1",
         "/sys/devices/platform/soc/9c0000000.pcie/pci0001:00/0001:00:00.0/0001:01:00.0/0001:02:03.0"},
        {"0001:02:07.0", "0x1b21", "0x1182", "0x1b21", "0x118f", "0x060400", "0x00", "-1",
         "/sys/devices/platform/soc/9c0000000.pcie/pci0001:00/0001:00:00.0/0001:01:00.0/0001:02:07.0"},
        %% Synthetic bridge with allowlisted Coral VID/DID and PCI bridge class 0x060400: must be excluded.
        {"0001:02:09.0", "0x1ac1", "0x089a", "0x1ac1", "0x089a", "0x060400", "0x00", "-1",
         "/sys/devices/platform/soc/9c0000000.pcie/pci0001:00/0001:00:00.0/0001:01:00.0/0001:02:09.0"},
        {"0001:03:00.0", "0x1ac1", "0x089a", "0x1ac1", "0x089a", "0x0880ff", "0x00", "-1",
         "/sys/devices/platform/soc/9c0000000.pcie/pci0001:00/0001:00:00.0/0001:01:00.0/0001:02:03.0/0001:03:00.0"},
        {"0001:04:00.0", "0x1ac1", "0x089a", "0x1ac1", "0x089a", "0x0880ff", "0x00", "-1",
         "/sys/devices/platform/soc/9c0000000.pcie/pci0001:00/0001:00:00.0/0001:01:00.0/0001:02:07.0/0001:04:00.0"}
    ],
    ?assertEqual(false, silico_npu_linux_pure:is_allowlisted_pci_device(16#1ac1, 16#089a, 16#089a, 16#060400)),
    TmpRoot = filename:join(tmp_base_dir(), "silico_npu_dual_coral_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(TmpRoot, "x")),
    try
        RawDevices = lists:filtermap(
            fun({Slot, Vid, Did, Svid, Sdid, PClass, Rev, Numa, PhysPath}) ->
                Dir = filename:join(TmpRoot, Slot),
                ok = filelib:ensure_dir(filename:join(Dir, "x")),
                ok = file:write_file(filename:join(Dir, "vendor"), [Vid, "\n"]),
                ok = file:write_file(filename:join(Dir, "device"), [Did, "\n"]),
                ok = file:write_file(filename:join(Dir, "subsystem_vendor"), [Svid, "\n"]),
                ok = file:write_file(filename:join(Dir, "subsystem_device"), [Sdid, "\n"]),
                ok = file:write_file(filename:join(Dir, "class"), [PClass, "\n"]),
                ok = file:write_file(filename:join(Dir, "revision"), [Rev, "\n"]),
                ok = file:write_file(filename:join(Dir, "numa_node"), [Numa, "\n"]),
                ok = file:write_file(filename:join(Dir, "uevent"), ["PCI_SLOT_NAME=", Slot, "\n"]),
                ok = file:write_file(filename:join(Dir, "current_link_speed"), <<"5.0 GT/s PCIe\n">>),
                ok = file:write_file(filename:join(Dir, "current_link_width"), <<"1\n">>),
                ok = file:write_file(filename:join(Dir, "max_link_speed"), <<"5.0 GT/s PCIe\n">>),
                ok = file:write_file(filename:join(Dir, "max_link_width"), <<"1\n">>),
                {PciMap, NumaVal} = silico_npu_linux_pure:read_pci_info(Dir),
                case silico_npu_linux_pure:is_allowlisted_pci_device(
                    maps:get(vendor_id, PciMap, undefined),
                    maps:get(device_id, PciMap, undefined),
                    maps:get(subsystem_device_id, PciMap, undefined),
                    maps:get(pci_class, PciMap, undefined)
                ) of
                    false ->
                        false;
                    true ->
                        Dev0 = #{
                            id => list_to_binary(PhysPath),
                            name => list_to_binary(Slot),
                            bus => pci,
                            phase => 2,
                            state => unknown,
                            pci => PciMap,
                            iommu_groups => [],
                            details => #{<<"linux.subsystem">> => <<"pci">>}
                        },
                        Dev1 = case NumaVal of undefined -> Dev0; N -> Dev0#{numa_node => N} end,
                        {true, Dev1}
                end
            end,
            Fixtures
        ),
        ?assertEqual(2, length(RawDevices)),

        Raw = #{
            os => linux,
            arch => riscv64,
            kernel_release => <<"7.0.0">>,
            complete => true,
            warnings => [],
            raw_devices => RawDevices
        },
        Snap = silico_npu:normalize_raw(Raw, pure_erlang),
        Devs = maps:get(devices, Snap),
        ?assertEqual(2, length(Devs)),
        [Coral0, Coral1] = Devs,
        lists:foreach(
            fun({ExpectedSlot, Dev}) ->
                ?assertEqual(ExpectedSlot, maps:get(name, Dev)),
                ?assertEqual(<<"Google">>, maps:get(vendor, Dev)),
                ?assertEqual(<<"edge-tpu">>, maps:get(family, Dev)),
                ?assertNot(maps:is_key(model, Dev)),
                ?assertNot(maps:is_key(driver, Dev)),
                ?assertNot(maps:is_key(device_path, Dev)),
                ?assertNot(maps:is_key(accessible, Dev)),
                ?assertNot(maps:is_key(numa_node, Dev)),
                ?assertEqual(pci, maps:get(bus, Dev)),
                ?assertEqual(unknown, maps:get(state, Dev)),
                Pci = maps:get(pci, Dev),
                ?assertEqual(ExpectedSlot, maps:get(slot, Pci)),
                ?assertEqual(16#1ac1, maps:get(vendor_id, Pci)),
                ?assertEqual(16#089a, maps:get(device_id, Pci)),
                ?assertEqual(16#1ac1, maps:get(subsystem_vendor_id, Pci)),
                ?assertEqual(16#089a, maps:get(subsystem_device_id, Pci)),
                ?assertEqual(16#0880ff, maps:get(pci_class, Pci)),
                ?assertEqual(0, maps:get(revision, Pci)),
                ?assertEqual(5000, maps:get(current_link_speed_mts, Pci)),
                ?assertEqual(1, maps:get(current_link_width, Pci)),
                ?assertEqual(5000, maps:get(max_link_speed_mts, Pci)),
                ?assertEqual(1, maps:get(max_link_width, Pci))
            end,
            [{<<"0001:03:00.0">>, Coral0}, {<<"0001:04:00.0">>, Coral1}]
        ),
        {ok, Caps} = silico_npu:capabilities(Snap),
        ?assertEqual(2, maps:get(<<"npu.count">>, Caps)),
        ?assertEqual(0, maps:get(<<"npu.ready_count">>, Caps)),
        ?assertEqual(0, maps:get(<<"npu.accessible_count">>, Caps)),
        ?assertEqual([<<"edge-tpu">>], maps:get(<<"npu.families">>, Caps)),
        ?assertEqual([<<"pci">>], maps:get(<<"npu.buses">>, Caps)),
        ?assertEqual([], maps:get(<<"npu.drivers">>, Caps)),
        ?assertEqual(true, maps:get(<<"npu.probe_complete">>, Caps))
    after
        _ = file:del_dir_r(TmpRoot)
    end.

pci_edge_input_parsing_test() ->
    TmpRoot = filename:join(tmp_base_dir(), "silico_npu_pci_edge_" ++ integer_to_list(erlang:unique_integer([positive]))),
    Dir = filename:join(TmpRoot, "0001:03:00.0"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    try
        ok = file:write_file(filename:join(Dir, "vendor"), <<"0x+1ac1\n">>),
        ok = file:write_file(filename:join(Dir, "device"), <<"0x089axyz\n">>),
        ok = file:write_file(filename:join(Dir, "subsystem_vendor"), <<"0x10000000000000000\n">>),
        ok = file:write_file(filename:join(Dir, "revision"), <<"-1\n">>),
        ok = file:write_file(filename:join(Dir, "class"), <<"0x\n">>),
        ok = file:write_file(filename:join(Dir, "current_link_width"), <<"+1\n">>),
        ok = file:write_file(filename:join(Dir, "max_link_width"), <<"1x\n">>),
        ok = file:write_file(filename:join(Dir, "numa_node"), <<"0abc\n">>),

        {PciMap, Numa} = silico_npu_linux_pure:read_pci_info(Dir),
        ?assertNot(maps:is_key(vendor_id, PciMap)),
        ?assertNot(maps:is_key(device_id, PciMap)),
        ?assertNot(maps:is_key(subsystem_vendor_id, PciMap)),
        ?assertNot(maps:is_key(revision, PciMap)),
        ?assertNot(maps:is_key(pci_class, PciMap)),
        ?assertNot(maps:is_key(current_link_width, PciMap)),
        ?assertNot(maps:is_key(max_link_width, PciMap)),
        ?assertEqual(undefined, Numa),

        %% CRLF trim, trailing NUL, vertical-tab/form-feed sign bypass, embedded NUL, and double-prefix edge inputs
        CrlfDir = filename:join(TmpRoot, "0001:04:00.0"),
        EdgeDir = filename:join(TmpRoot, "0001:05:00.0"),
        ok = filelib:ensure_dir(filename:join(CrlfDir, "x")),
        ok = filelib:ensure_dir(filename:join(EdgeDir, "x")),
        ok = file:write_file(filename:join(CrlfDir, "vendor"), <<"0x1ac1\r\n">>),
        ok = file:write_file(filename:join(CrlfDir, "device"), <<" 089a\r\n">>),
        ok = file:write_file(filename:join(CrlfDir, "current_link_width"), <<"16\r\n">>),
        ok = file:write_file(filename:join(CrlfDir, "max_link_width"), <<"4", 0, "\r\n">>),
        ok = file:write_file(filename:join(CrlfDir, "numa_node"), <<"0\r\n">>),
        {CrlfPci, CrlfNuma} = silico_npu_linux_pure:read_pci_info(CrlfDir),
        ?assertEqual(16#1ac1, maps:get(vendor_id, CrlfPci)),
        ?assertEqual(16#089a, maps:get(device_id, CrlfPci)),
        ?assertEqual(16, maps:get(current_link_width, CrlfPci)),
        ?assertEqual(4, maps:get(max_link_width, CrlfPci)),
        ?assertEqual(0, CrlfNuma),

        ok = file:write_file(filename:join(EdgeDir, "vendor"), <<12, "1ac1\n">>),
        ok = file:write_file(filename:join(EdgeDir, "device"), <<"0x0x089a\n">>),
        ok = file:write_file(filename:join(EdgeDir, "subsystem_vendor"), <<"1", 0, "X">>),
        ok = file:write_file(filename:join(EdgeDir, "current_link_width"), <<11, "-1">>),
        ok = file:write_file(filename:join(EdgeDir, "max_link_width"), <<12, "+16">>),
        ok = file:write_file(filename:join(EdgeDir, "revision"), <<(binary:copy(<<"0">>, 62))/binary, "1x">>),
        ok = file:write_file(filename:join(EdgeDir, "numa_node"), <<"+0\n">>),
        {EdgePci, EdgeNuma} = silico_npu_linux_pure:read_pci_info(EdgeDir),
        ?assertNot(maps:is_key(vendor_id, EdgePci)),
        ?assertNot(maps:is_key(device_id, EdgePci)),
        ?assertNot(maps:is_key(subsystem_vendor_id, EdgePci)),
        ?assertNot(maps:is_key(current_link_width, EdgePci)),
        ?assertNot(maps:is_key(max_link_width, EdgePci)),
        ?assertNot(maps:is_key(revision, EdgePci)),
        ?assertEqual(undefined, EdgeNuma),

        %% Exact 127-byte numeric and dev file cap parity (127 bytes accepted, 128 bytes rejected)
        CapOkDir = filename:join(TmpRoot, "0001:06:00.0"),
        CapOverDir = filename:join(TmpRoot, "0001:07:00.0"),
        ok = filelib:ensure_dir(filename:join(CapOkDir, "x")),
        ok = filelib:ensure_dir(filename:join(CapOverDir, "x")),
        ok = file:write_file(filename:join(CapOkDir, "vendor"), <<(binary:copy(<<" ">>, 121))/binary, "0x1ac1">>),
        ok = file:write_file(filename:join(CapOkDir, "device"), <<(binary:copy(<<"0">>, 123))/binary, "089a">>),
        ok = file:write_file(filename:join(CapOkDir, "class"), <<(binary:copy(<<"0">>, 121))/binary, "060400">>),
        ok = file:write_file(filename:join(CapOkDir, "current_link_width"), <<(binary:copy(<<" ">>, 125))/binary, "16">>),
        ok = file:write_file(filename:join(CapOkDir, "max_link_width"), <<(binary:copy(<<"0">>, 125))/binary, "16">>),
        ok = file:write_file(filename:join(CapOkDir, "numa_node"), <<(binary:copy(<<" ">>, 126))/binary, "0">>),
        {CapOkPci, CapOkNuma} = silico_npu_linux_pure:read_pci_info(CapOkDir),
        ?assertEqual(16#1ac1, maps:get(vendor_id, CapOkPci)),
        ?assertEqual(16#089a, maps:get(device_id, CapOkPci)),
        ?assertEqual(16#060400, maps:get(pci_class, CapOkPci)),
        ?assertEqual(16, maps:get(current_link_width, CapOkPci)),
        ?assertEqual(16, maps:get(max_link_width, CapOkPci)),
        ?assertEqual(0, CapOkNuma),
        ?assertEqual(false, silico_npu_linux_pure:is_allowlisted_pci_device(
            maps:get(vendor_id, CapOkPci), maps:get(device_id, CapOkPci), undefined, maps:get(pci_class, CapOkPci))),

        ok = file:write_file(filename:join(CapOverDir, "vendor"), <<(binary:copy(<<" ">>, 122))/binary, "0x1ac1">>),
        ok = file:write_file(filename:join(CapOverDir, "device"), <<(binary:copy(<<"0">>, 124))/binary, "089a">>),
        ok = file:write_file(filename:join(CapOverDir, "class"), <<(binary:copy(<<"0">>, 122))/binary, "060400">>),
        ok = file:write_file(filename:join(CapOverDir, "current_link_width"), <<(binary:copy(<<" ">>, 126))/binary, "16">>),
        ok = file:write_file(filename:join(CapOverDir, "max_link_width"), <<(binary:copy(<<"0">>, 126))/binary, "16">>),
        ok = file:write_file(filename:join(CapOverDir, "numa_node"), <<(binary:copy(<<" ">>, 127))/binary, "0">>),
        {CapOverPci, CapOverNuma} = silico_npu_linux_pure:read_pci_info(CapOverDir),
        ?assertNot(maps:is_key(vendor_id, CapOverPci)),
        ?assertNot(maps:is_key(device_id, CapOverPci)),
        ?assertNot(maps:is_key(pci_class, CapOverPci)),
        ?assertNot(maps:is_key(current_link_width, CapOverPci)),
        ?assertNot(maps:is_key(max_link_width, CapOverPci)),
        ?assertEqual(undefined, CapOverNuma),

        %% Strict dev major:minor grammar, 127-byte cap, and UINT_MAX bounds
        DevFile = filename:join(TmpRoot, "dev"),
        ok = file:write_file(DevFile, <<"261:0\r\n">>),
        ?assertEqual({261, 0}, silico_npu_linux_pure:read_dev_major_minor(DevFile)),
        ok = file:write_file(DevFile, <<"0:4294967295\n">>),
        ?assertEqual({0, 4294967295}, silico_npu_linux_pure:read_dev_major_minor(DevFile)),
        ok = file:write_file(DevFile, <<(binary:copy(<<" ">>, 124))/binary, "1:2">>),
        ?assertEqual({1, 2}, silico_npu_linux_pure:read_dev_major_minor(DevFile)),
        lists:foreach(
            fun(Bad) ->
                ok = file:write_file(DevFile, Bad),
                ?assertEqual(undefined, silico_npu_linux_pure:read_dev_major_minor(DevFile))
            end,
            [
                <<(binary:copy(<<" ">>, 125))/binary, "1:2">>,
                <<"+8:1\n">>,
                <<"1:-0\n">>,
                <<"4294967296:0\n">>,
                <<"0:4294967296\n">>,
                <<"8: 1\n">>,
                <<"1: +2\n">>,
                <<"8:1:2\n">>,
                <<11, "8:1\n">>,
                <<"8:", 12, "1\n">>,
                <<"8:1", 0, "x">>
            ]
        ),

        %% USB dev node formatting never overflows into "***"
        ?assertEqual("/dev/bus/usb/001/002", silico_npu_linux_pure:format_usb_dev_node(1, 2)),
        ?assertEqual("/dev/bus/usb/012/345", silico_npu_linux_pure:format_usb_dev_node(12, 345)),
        ?assertEqual("/dev/bus/usb/1000/001", silico_npu_linux_pure:format_usb_dev_node(1000, 1))
    after
        _ = file:del_dir_r(TmpRoot)
    end.

checked_sysfs_dir_listing_test() ->
    TmpRoot = filename:join(tmp_base_dir(), "silico_npu_dir_check_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ReadableDir = filename:join(TmpRoot, "readable"),
    RocketDir = filename:join(TmpRoot, "rocket"),
    ArmChinaDir = filename:join(TmpRoot, "armchina_cores"),
    MissingDir = filename:join(TmpRoot, "does_not_exist"),
    RegFile = filename:join(TmpRoot, "not_a_dir"),
    ok = filelib:ensure_dir(filename:join(ReadableDir, "x")),
    ok = filelib:ensure_dir(filename:join(RocketDir, "x")),
    ok = filelib:ensure_dir(filename:join(ArmChinaDir, "x")),
    try
        ok = file:write_file(filename:join(ReadableDir, "z_node"), <<>>),
        ok = file:write_file(filename:join(ReadableDir, "a_node"), <<>>),
        ok = file:write_file(filename:join(ReadableDir, "m_node"), <<>>),
        ok = file:write_file(filename:join(ReadableDir, ".hidden"), <<>>),
        ok = file:write_file(RegFile, <<"x\n">>),

        %% Sorted non-dot listing, ENOENT, and ENOTDIR all leave complete = true with no warnings.
        ?assertEqual({["a_node", "m_node", "z_node"], [], true},
                     silico_npu_linux_pure:list_dir_entries_checked(ReadableDir, <<"rocket">>)),
        ?assertEqual({[], [], true},
                     silico_npu_linux_pure:list_dir_entries_checked(MissingDir, <<"rocket">>)),
        ?assertEqual({[], [], true},
                     silico_npu_linux_pure:list_dir_entries_checked(RegFile, <<"armchina_cores">>)),

        %% Unreadable (EACCES) nested Rocket and Arm China core dirs must set complete = false
        %% and emit sysfs_dir_unreadable:<label>, matching the C NIF helper.
        ok = file:change_mode(RocketDir, 8#000),
        ok = file:change_mode(ArmChinaDir, 8#000),
        case is_effective_root() of
            true ->
                ok;
            false ->
                {[], WRocket, CRocket} = silico_npu_linux_pure:list_dir_entries_checked(RocketDir, <<"rocket">>),
                {[], WArm, CArm} = silico_npu_linux_pure:list_dir_entries_checked(ArmChinaDir, <<"armchina_cores">>),
                ?assertEqual([<<"sysfs_dir_unreadable:rocket">>], WRocket),
                ?assertEqual(false, CRocket),
                ?assertEqual([<<"sysfs_dir_unreadable:armchina_cores">>], WArm),
                ?assertEqual(false, CArm),
                Snap = silico_npu:normalize_raw(#{
                    os => linux,
                    arch => aarch64,
                    complete => CRocket andalso CArm,
                    warnings => WRocket ++ WArm,
                    raw_devices => []
                }, pure_erlang),
                ?assertEqual(false, maps:get(complete, maps:get(probe, Snap))),
                ?assertEqual([<<"sysfs_dir_unreadable:armchina_cores">>, <<"sysfs_dir_unreadable:rocket">>],
                             maps:get(warnings, maps:get(probe, Snap))),
                {ok, Caps} = silico_npu:capabilities(Snap),
                ?assertEqual(false, maps:get(<<"npu.probe_complete">>, Caps))
        end
    after
        _ = file:change_mode(RocketDir, 8#755),
        _ = file:change_mode(ArmChinaDir, 8#755),
        _ = file:del_dir_r(TmpRoot)
    end.

tegra_nvdla_discovery_and_normalization_test() ->
    %% Compatible and driver allowlist predicates
    ?assertEqual(true, silico_npu_ids:is_nvidia_nvdla_compatible(<<"nvidia,tegra194-nvdla">>)),
    ?assertEqual(true, silico_npu_ids:is_nvidia_nvdla_compatible(<<"nvidia,tegra234-nvdla">>)),
    ?assertEqual(true, silico_npu_ids:is_nvidia_nvdla_compatible(<<"nvidia,tegra264-nvdla">>)),
    ?assertEqual(true, silico_npu_ids:is_nvidia_nvdla_compatible(<<"nvidia,nvdla">>)),
    ?assertEqual(false, silico_npu_ids:is_nvidia_nvdla_compatible(<<"nvidia,tegra194-pva">>)),
    ?assertEqual(false, silico_npu_ids:is_nvidia_nvdla_compatible(<<"nvidia,tegra234-host1x">>)),
    ?assertEqual(false, silico_npu_ids:is_nvidia_nvdla_compatible(<<"nvidia,-nvdla">>)),
    ?assertEqual(false, silico_npu_ids:is_nvidia_nvdla_compatible(<<"nvidia,tegra194-nvdla-falcon">>)),
    ?assertEqual(false, silico_npu_ids:is_nvidia_nvdla_compatible(<<"other,tegra194-nvdla">>)),
    ?assertEqual(false, silico_npu_ids:is_nvidia_nvdla_compatible(<<>>)),
    ?assertEqual(false, silico_npu_ids:is_nvidia_nvdla_compatible(undefined)),

    ?assertEqual(true, silico_npu_ids:is_nvidia_nvdla_driver(<<"nvdla">>)),
    ?assertEqual(true, silico_npu_ids:is_nvidia_nvdla_driver(<<"nvhost-nvdla">>)),
    ?assertEqual(true, silico_npu_ids:is_nvidia_nvdla_driver(<<"nvhost_nvdla">>)),
    ?assertEqual(false, silico_npu_ids:is_nvidia_nvdla_driver(<<"gk20a">>)),
    ?assertEqual(false, silico_npu_ids:is_nvidia_nvdla_driver(<<"nvgpu">>)),
    ?assertEqual(false, silico_npu_ids:is_nvidia_nvdla_driver(<<"pva">>)),
    ?assertEqual(false, silico_npu_ids:is_nvidia_nvdla_driver(undefined)),

    ?assertEqual(true, silico_npu_linux_pure:is_safe_dev_token("nvdla0")),
    ?assertEqual(true, silico_npu_linux_pure:is_safe_dev_token("nvhost-nvdla1")),
    ?assertEqual(false, silico_npu_linux_pure:is_safe_dev_token("")),
    ?assertEqual(false, silico_npu_linux_pure:is_safe_dev_token(".")),
    ?assertEqual(false, silico_npu_linux_pure:is_safe_dev_token("..")),
    ?assertEqual(false, silico_npu_linux_pure:is_safe_dev_token("../nvdla0")),
    ?assertEqual(false, silico_npu_linux_pure:is_safe_dev_token("a/b")),

    ?assertEqual("nvdla0", silico_npu_linux_pure:extract_nvdla_name_from_entry("15880000.nvdla0")),
    ?assertEqual("nvdla1", silico_npu_linux_pure:extract_nvdla_name_from_entry("158c0000.nvdla1")),
    ?assertEqual("nvdla0", silico_npu_linux_pure:extract_nvdla_name_from_entry("13e10000.host1x:nvdla0@15880000")),
    ?assertEqual("nvdla0", silico_npu_linux_pure:extract_nvdla_name_from_entry("nvdla0")),

    %% Temporary sysfs + /dev fixture testing Tegra194 bound dual-DLA, Tegra234 unbound & alt-driver,
    %% host1x PVA exclusion, Phase 1 + Phase 2 deduplication, missing char node, and accel coexistence.
    TmpRoot = filename:join(tmp_base_dir(), "silico_npu_nvdla_" ++ integer_to_list(erlang:unique_integer([positive]))),
    DevRoot = filename:join(TmpRoot, "dev"),
    DrvRoot = filename:join([TmpRoot, "bus", "platform", "drivers", "nvdla"]),
    AltDrvRoot = filename:join([TmpRoot, "bus", "platform", "drivers", "nvhost-nvdla"]),
    PvaDrvRoot = filename:join([TmpRoot, "bus", "platform", "drivers", "pva"]),
    PlatDevs = filename:join([TmpRoot, "bus", "platform", "devices"]),
    Host1xT194 = filename:join([TmpRoot, "devices", "platform", "13e10000.host1x"]),
    Host1xT234 = filename:join([TmpRoot, "devices", "platform", "host1x"]),
    IommuRoot = filename:join([TmpRoot, "kernel", "iommu_groups"]),

    Dla0 = filename:join(Host1xT194, "15880000.nvdla0"),
    Dla1 = filename:join(Host1xT194, "158c0000.nvdla1"),
    Pva0 = filename:join(Host1xT194, "16000000.pva0"),
    Dla2 = filename:join(Host1xT234, "15880000.nvdla2"),
    Dla3 = filename:join(Host1xT234, "158c0000.nvdla3"),
    DlaAccel = filename:join(Host1xT234, "15900000.nvdla4"),

    lists:foreach(
        fun(D) -> ok = filelib:ensure_dir(filename:join(D, "x")) end,
        [
            DevRoot, DrvRoot, AltDrvRoot, PvaDrvRoot, PlatDevs,
            filename:join(IommuRoot, "28"), filename:join(IommuRoot, "29"),
            filename:join(Dla0, "of_node"), filename:join(Dla0, "power"),
            filename:join([Dla0, "13e10000.host1x", "nvhost-ctrl-nvdla0"]),
            filename:join([Dla0, "13e10000.host1x", "nvhost-nvdla0"]),
            filename:join(Dla1, "of_node"), filename:join(Dla1, "power"),
            filename:join([Dla1, "13e10000.host1x", "nvhost-ctrl-nvdla1"]),
            filename:join([Dla1, "13e10000.host1x", "nvhost-nvdla1"]),
            filename:join(Pva0, "of_node"),
            filename:join(Dla2, "power"),
            filename:join(Dla3, "of_node"), filename:join(Dla3, "power"),
            filename:join(DlaAccel, "of_node"), filename:join(DlaAccel, "accel")
        ]
    ),
    try
        %% Tegra194 nvdla0 (bound to nvdla, rw char dev)
        ok = file:write_file(filename:join([Dla0, "of_node", "compatible"]), <<"nvidia,tegra194-nvdla", 0>>),
        ok = file:write_file(filename:join([Dla0, "of_node", "name"]), <<"nvdla0", 0>>),
        ok = file:write_file(filename:join(Dla0, "uevent"), <<
            "DRIVER=nvdla\n"
            "OF_NAME=nvdla0\n"
            "OF_COMPATIBLE_0=nvidia,tegra194-nvdla\n"
            "OF_COMPATIBLE_N=1\n"
            "MODALIAS=of:Nnvdla0T(null)Cnvidia,tegra194-nvdla\n"
        >>),
        ok = file:write_file(filename:join(Dla0, "modalias"), <<"of:Nnvdla0T(null)Cnvidia,tegra194-nvdla\n">>),
        ok = file:write_file(filename:join([Dla0, "power", "runtime_status"]), <<"suspended\n">>),
        ok = file:write_file(filename:join([Dla0, "13e10000.host1x", "nvhost-ctrl-nvdla0", "dev"]), <<"506:54\n">>),
        ok = file:write_file(filename:join([Dla0, "13e10000.host1x", "nvhost-nvdla0", "dev"]), <<"506:53\n">>),
        ok = file:make_symlink(DrvRoot, filename:join(Dla0, "driver")),
        ok = file:make_symlink(filename:join(IommuRoot, "28"), filename:join(Dla0, "iommu_group")),
        DevNode0 = filename:join(DevRoot, "nvhost-nvdla0"),
        ok = file:write_file(DevNode0, <<>>),
        ok = file:change_mode(DevNode0, 8#660),

        %% Tegra194 nvdla1 (bound to nvdla, read-only char dev -> accessible=false for non-root)
        ok = file:write_file(filename:join([Dla1, "of_node", "compatible"]), <<"nvidia,tegra194-nvdla", 0>>),
        ok = file:write_file(filename:join([Dla1, "of_node", "name"]), <<"nvdla1", 0>>),
        ok = file:write_file(filename:join(Dla1, "uevent"), <<
            "DRIVER=nvdla\n"
            "OF_NAME=nvdla1\n"
            "OF_COMPATIBLE_0=nvidia,tegra194-nvdla\n"
            "OF_COMPATIBLE_N=1\n"
            "MODALIAS=of:Nnvdla1T(null)Cnvidia,tegra194-nvdla\n"
        >>),
        ok = file:write_file(filename:join(Dla1, "modalias"), <<"of:Nnvdla1T(null)Cnvidia,tegra194-nvdla\n">>),
        ok = file:write_file(filename:join([Dla1, "power", "runtime_status"]), <<"active\n">>),
        ok = file:write_file(filename:join([Dla1, "13e10000.host1x", "nvhost-ctrl-nvdla1", "dev"]), <<"506:58\n">>),
        ok = file:write_file(filename:join([Dla1, "13e10000.host1x", "nvhost-nvdla1", "dev"]), <<"506:57\n">>),
        ok = file:make_symlink(DrvRoot, filename:join(Dla1, "driver")),
        ok = file:make_symlink(filename:join(IommuRoot, "29"), filename:join(Dla1, "iommu_group")),
        DevNode1 = filename:join(DevRoot, "nvhost-nvdla1"),
        ok = file:write_file(DevNode1, <<>>),
        ok = file:change_mode(DevNode1, 8#440),

        %% Non-NVDLA Tegra vision accelerator (must be ignored)
        ok = file:write_file(filename:join([Pva0, "of_node", "compatible"]), <<"nvidia,tegra194-pva", 0>>),
        ok = file:write_file(filename:join(Pva0, "uevent"), <<"DRIVER=pva\nOF_NAME=pva0\nOF_COMPATIBLE_0=nvidia,tegra194-pva\n">>),
        ok = file:make_symlink(PvaDrvRoot, filename:join(Pva0, "driver")),

        %% Tegra234 unbound NVDLA matched via uevent OF_COMPATIBLE_0 fallback (no of_node/compatible)
        ok = file:write_file(filename:join(Dla2, "uevent"), <<
            "OF_NAME=nvdla2\n"
            "OF_COMPATIBLE_0=nvidia,tegra234-nvdla\n"
            "OF_COMPATIBLE_N=1\n"
        >>),
        ok = file:write_file(filename:join([Dla2, "power", "runtime_status"]), <<"suspended\n">>),

        %% Tegra234 NVDLA bound to alt driver name with multi-entry DT compatible + char node
        ok = file:write_file(filename:join([Dla3, "of_node", "compatible"]),
                             <<"vendor,custom-dla", 0, "nvidia,tegra234-nvdla", 0>>),
        ok = file:write_file(filename:join([Dla3, "of_node", "name"]), <<"nvdla3", 0>>),
        ok = file:write_file(filename:join([Dla3, "power", "runtime_status"]), <<"active\n">>),
        ok = file:make_symlink(AltDrvRoot, filename:join(Dla3, "driver")),
        DevNode3 = filename:join(DevRoot, "nvhost-nvdla3"),
        ok = file:write_file(DevNode3, <<>>),
        ok = file:change_mode(DevNode3, 8#660),

        %% Bound nvdla device with an accel/ subdir (must be skipped by probe_tegra_nvdla_dir to let accel own it)
        ok = file:write_file(filename:join([DlaAccel, "of_node", "compatible"]), <<"nvidia,tegra234-nvdla", 0>>),
        ok = file:make_symlink(DrvRoot, filename:join(DlaAccel, "driver")),

        %% Populate drivers/nvdla and bus/platform/devices symlinks + non-device sysfs entries
        ok = file:write_file(filename:join(DrvRoot, "bind"), <<>>),
        ok = file:write_file(filename:join(DrvRoot, "unbind"), <<>>),
        ok = file:write_file(filename:join(DrvRoot, "uevent"), <<>>),
        ok = file:make_symlink(TmpRoot, filename:join(DrvRoot, "module")),
        ok = file:make_symlink(Dla0, filename:join(DrvRoot, "15880000.nvdla0")),
        ok = file:make_symlink(Dla1, filename:join(DrvRoot, "158c0000.nvdla1")),
        ok = file:make_symlink(DlaAccel, filename:join(DrvRoot, "15900000.nvdla4")),

        ok = file:make_symlink(Dla0, filename:join(PlatDevs, "15880000.nvdla0")),
        ok = file:make_symlink(Dla1, filename:join(PlatDevs, "158c0000.nvdla1")),
        ok = file:make_symlink(Pva0, filename:join(PlatDevs, "16000000.pva0")),
        ok = file:make_symlink(Dla2, filename:join(PlatDevs, "15880000.nvdla2")),
        ok = file:make_symlink(Dla3, filename:join(PlatDevs, "158c0000.nvdla3")),
        ok = file:make_symlink(DlaAccel, filename:join(PlatDevs, "15900000.nvdla4")),

        ResolveFun = fun silico_npu_linux_pure:resolve_realpath/1,
        {P1Devs, P1Warns, P1Comp} = silico_npu_linux_pure:probe_tegra_nvdla_dir(DrvRoot, DevRoot, ResolveFun),
        {P2Devs, P2Warns, P2Comp} = silico_npu_linux_pure:probe_platform_nvdla_dir(PlatDevs, DevRoot, ResolveFun),
        ?assertEqual(true, P1Comp),
        ?assertEqual(true, P2Comp),
        ?assertEqual([], P1Warns),
        ?assertEqual([], P2Warns),
        ?assertEqual(2, length(P1Devs)),
        ?assertEqual(5, length(P2Devs)),

        %% Include a synthetic Phase 1 accel0 for DlaAccel so Phase 2 DlaAccel deduplicates cleanly too.
        {ok, DlaAccelReal} = silico_npu_linux_pure:resolve_realpath(DlaAccel),
        AccelDev = #{
            id => list_to_binary(DlaAccelReal),
            name => <<"accel0">>,
            bus => soc,
            phase => 1,
            driver => <<"nvdla">>,
            state => ready,
            device_path => <<"/dev/accel/accel0">>,
            accessible => true,
            details => #{
                <<"linux.subsystem">> => <<"accel">>,
                <<"dt.compatible">> => <<"nvidia,tegra234-nvdla">>
            }
        },
        Snap = silico_npu:normalize_raw(#{
            os => linux,
            arch => aarch64,
            kernel_release => <<"5.15.0">>,
            complete => true,
            warnings => P1Warns ++ P2Warns,
            raw_devices => [AccelDev] ++ P1Devs ++ P2Devs
        }, pure_erlang),
        ?assertEqual([], maps:get(warnings, maps:get(probe, Snap))),
        Devs = maps:get(devices, Snap),
        ?assertEqual(5, length(Devs)),

        ByName = maps:from_list([{maps:get(name, D), D} || D <- Devs]),
        D0 = maps:get(<<"nvdla0">>, ByName),
        D1 = maps:get(<<"nvdla1">>, ByName),
        D2 = maps:get(<<"nvdla2">>, ByName),
        D3 = maps:get(<<"nvdla3">>, ByName),
        DAccel = maps:get(<<"accel0">>, ByName),

        ?assertEqual(<<"NVIDIA">>, maps:get(vendor, D0)),
        ?assertEqual(<<"nvdla">>, maps:get(family, D0)),
        ?assertEqual(soc, maps:get(bus, D0)),
        ?assertEqual(<<"nvdla">>, maps:get(driver, D0)),
        ?assertEqual(ready, maps:get(state, D0)),
        ?assertEqual(list_to_binary(DevNode0), maps:get(device_path, D0)),
        ?assertEqual(true, maps:get(accessible, D0)),
        ?assertEqual([28], maps:get(iommu_groups, D0)),
        ?assertEqual(<<"nvidia,tegra194-nvdla">>, maps:get(<<"dt.compatible">>, maps:get(details, D0))),
        ?assertEqual(506, maps:get(<<"linux.dev_major">>, maps:get(details, D0))),
        ?assertEqual(53, maps:get(<<"linux.dev_minor">>, maps:get(details, D0))),
        ?assertEqual(<<"suspended">>, maps:get(<<"linux.power_runtime_status">>, maps:get(details, D0))),

        ?assertEqual(<<"NVIDIA">>, maps:get(vendor, D1)),
        ?assertEqual(<<"nvdla">>, maps:get(family, D1)),
        ?assertEqual(ready, maps:get(state, D1)),
        ?assertEqual(list_to_binary(DevNode1), maps:get(device_path, D1)),
        case is_effective_root() of
            true -> ok;
            false -> ?assertEqual(false, maps:get(accessible, D1))
        end,
        ?assertEqual([29], maps:get(iommu_groups, D1)),
        ?assertEqual(506, maps:get(<<"linux.dev_major">>, maps:get(details, D1))),
        ?assertEqual(57, maps:get(<<"linux.dev_minor">>, maps:get(details, D1))),
        ?assertEqual(<<"active">>, maps:get(<<"linux.power_runtime_status">>, maps:get(details, D1))),

        %% Unbound Tegra234 device
        ?assertEqual(<<"NVIDIA">>, maps:get(vendor, D2)),
        ?assertEqual(<<"nvdla">>, maps:get(family, D2)),
        ?assertEqual(unknown, maps:get(state, D2)),
        ?assertNot(maps:is_key(driver, D2)),
        ?assertNot(maps:is_key(device_path, D2)),
        ?assertNot(maps:is_key(accessible, D2)),
        ?assertEqual(<<"nvidia,tegra234-nvdla">>, maps:get(<<"dt.compatible">>, maps:get(details, D2))),

        %% Alt-driver Tegra234 device
        ?assertEqual(<<"NVIDIA">>, maps:get(vendor, D3)),
        ?assertEqual(<<"nvdla">>, maps:get(family, D3)),
        ?assertEqual(<<"nvhost-nvdla">>, maps:get(driver, D3)),
        ?assertEqual(ready, maps:get(state, D3)),
        ?assertEqual(list_to_binary(DevNode3), maps:get(device_path, D3)),
        ?assertEqual(true, maps:get(accessible, D3)),
        ?assertEqual(<<"nvidia,tegra234-nvdla">>, maps:get(<<"dt.compatible">>, maps:get(details, D3))),

        %% DRM accel coexistence deduped cleanly
        ?assertEqual(<<"NVIDIA">>, maps:get(vendor, DAccel)),
        ?assertEqual(<<"nvdla">>, maps:get(family, DAccel)),
        ?assertEqual(<<"/dev/accel/accel0">>, maps:get(device_path, DAccel)),

        %% Missing char device node on bound driver emits exact warning without setting accessible
        ok = file:delete(DevNode0),
        {P1MissDevs, P1MissWarns, true} = silico_npu_linux_pure:probe_tegra_nvdla_dir(DrvRoot, DevRoot, ResolveFun),
        ?assert(lists:member(list_to_binary("missing_device_node:" ++ DevNode0), P1MissWarns)),
        MissSnap = silico_npu:normalize_raw(#{
            os => linux, arch => aarch64, warnings => P1MissWarns, raw_devices => P1MissDevs
        }, pure_erlang),
        MissByName = maps:from_list([{maps:get(name, D), D} || D <- maps:get(devices, MissSnap)]),
        MissD0 = maps:get(<<"nvdla0">>, MissByName),
        ?assertNot(maps:is_key(device_path, MissD0)),
        ?assertNot(maps:is_key(accessible, MissD0)),

        %% Source-level parity guard confirming C NIF implements both Tegra NVDLA probes and predicates
        CPath = filename:join(["c_src", "silico_npu_nif.c"]),
        case filelib:is_regular(CPath) of
            false ->
                ok;
            true ->
                {ok, CBin} = file:read_file(CPath),
                ?assertNotEqual(nomatch, binary:match(CBin, <<"probe_linux_tegra_nvdla(">>)),
                ?assertNotEqual(nomatch, binary:match(CBin, <<"probe_linux_platform_nvdla(">>)),
                ?assertNotEqual(nomatch, binary:match(CBin, <<"is_nvidia_nvdla_compatible_str(">>)),
                ?assertNotEqual(nomatch, binary:match(CBin, <<"is_nvidia_nvdla_driver(">>))
        end
    after
        _ = file:del_dir_r(TmpRoot)
    end.

google_tensor_edgetpu_discovery_and_deduplication_test() ->
    %% Compatible, driver, and platform node allowlist predicates for Tensor G1..G4
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_compatible(<<"google,darwinn">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_compatible(<<"google,edgetpu">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_compatible(<<"google,edgetpu-gs101">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_compatible(<<"google,edgetpu-rio">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_compatible(<<"google,edgetpu-zucca">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_compatible(<<"google,abrolhos">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_compatible(<<"google,janeiro">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_compatible(<<"google,rio">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_compatible(<<"google,zucca">>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_compatible(<<"google,edgetpu-">>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_compatible(<<"google,gs101-thermal">>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_compatible(<<"google,gxp">>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_compatible(<<"google,aoc">>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_compatible(<<"fsl,rio">>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_compatible(<<>>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_compatible(undefined)),

    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_driver(<<"edgetpu_platform">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_driver(<<"edgetpu-platform">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_driver(<<"edgetpu">>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_driver(<<"apex">>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_driver(<<"gxp">>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_driver(undefined)),

    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_node_name(<<"abrolhos">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_node_name(<<"janeiro">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_node_name(<<"rio">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_node_name(<<"zucca">>)),
    ?assertEqual(true, silico_npu_ids:is_google_edgetpu_node_name("janeiro")),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_node_name(<<"edgetpu-soc">>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_node_name(<<"gxp">>)),
    ?assertEqual(false, silico_npu_ids:is_google_edgetpu_node_name(undefined)),

    %% Mock sysfs + /dev fixture testing:
    %%  - /sys/class/edgetpu symlink dedup (edgetpu-soc + janeiro -> ONE physical device)
    %%  - Tensor G1 (abrolhos), G2 (janeiro), G3 (rio), G4 (zucca)
    %%  - /dev/edgetpu symlink preference vs /dev/<chip> vs /dev/edgetpu-soc fallback
    %%  - Bounded firmware_version / firmware_type reading
    %%  - Unreadable class subdir lexical symlink fallback + driver merge
    %%  - Negative controls (google,gxp, google,aoc, fsl,rio)
    TmpRoot = filename:join(tmp_base_dir(), "silico_npu_edgetpu_" ++ integer_to_list(erlang:unique_integer([positive]))),
    DevRoot = filename:join(TmpRoot, "dev"),
    DevRootRio = filename:join(TmpRoot, "dev_rio"),
    DevRootEmpty = filename:join(TmpRoot, "dev_empty"),
    ClassRoot = filename:join([TmpRoot, "class", "edgetpu"]),
    ClassRootRio = filename:join([TmpRoot, "class_rio", "edgetpu"]),
    DrvRoot = filename:join([TmpRoot, "bus", "platform", "drivers", "edgetpu_platform"]),
    PlatDevs = filename:join([TmpRoot, "bus", "platform", "devices"]),
    PlatBase = filename:join([TmpRoot, "devices", "platform"]),
    IommuRoot = filename:join([TmpRoot, "kernel", "iommu_groups"]),

    Janeiro = filename:join(PlatBase, "1ce00000.janeiro"),
    Abrolhos = filename:join(PlatBase, "1ce00000.abrolhos"),
    Rio = filename:join(PlatBase, "1ce00000.rio"),
    Zucca = filename:join(PlatBase, "1ce00000.zucca"),
    Gxp = filename:join(PlatBase, "1d000000.gxp"),
    Aoc = filename:join(PlatBase, "1e000000.aoc"),
    FslRio = filename:join(PlatBase, "1f000000.rio"),

    lists:foreach(
        fun(D) -> ok = filelib:ensure_dir(filename:join(D, "x")) end,
        [
            DevRoot, DevRootRio, DevRootEmpty, ClassRoot, ClassRootRio,
            DrvRoot, filename:join(DrvRoot, "module"), PlatDevs,
            filename:join(IommuRoot, "6"), filename:join(IommuRoot, "7"), filename:join(IommuRoot, "8"),
            filename:join(Janeiro, "of_node"), filename:join(Janeiro, "power"),
            filename:join([Janeiro, "edgetpu", "edgetpu-soc"]),
            filename:join([Janeiro, "edgetpu", "janeiro"]),
            filename:join(Abrolhos, "of_node"), filename:join(Abrolhos, "power"),
            filename:join([Abrolhos, "edgetpu", "abrolhos"]),
            filename:join([Abrolhos, "edgetpu", "edgetpu-soc"]),
            filename:join(Rio, "of_node"), filename:join(Rio, "power"),
            filename:join([Rio, "edgetpu", "edgetpu-soc"]),
            filename:join(Zucca, "power"),
            filename:join(Gxp, "of_node"),
            filename:join(Aoc, "of_node"),
            filename:join(FslRio, "of_node")
        ]
    ),
    try
        ok = file:write_file(filename:join([DrvRoot, "module", "version"]), <<"1.0\n">>),

        %% Tensor G2 (janeiro): both edgetpu-soc and janeiro class entries point to 1ce00000.janeiro
        ok = file:write_file(filename:join([Janeiro, "of_node", "compatible"]), <<"google,darwinn", 0>>),
        ok = file:write_file(filename:join([Janeiro, "of_node", "name"]), <<"janeiro", 0>>),
        ok = file:write_file(filename:join(Janeiro, "modalias"), <<"of:NjaneiroT(null)Cgoogle,darwinn\n">>),
        ok = file:write_file(filename:join(Janeiro, "uevent"), <<
            "DRIVER=edgetpu_platform\n"
            "OF_NAME=janeiro\n"
            "OF_COMPATIBLE_0=google,darwinn\n"
            "OF_COMPATIBLE_N=1\n"
        >>),
        ok = file:write_file(filename:join([Janeiro, "power", "runtime_status"]), <<"suspended\n">>),
        ok = file:write_file(filename:join(Janeiro, "firmware_version"), <<"1.0 vii=2 kci=3 cl=100000000\n">>),
        ok = file:write_file(filename:join(Janeiro, "firmware_type"), <<"prod\n">>),
        ok = file:write_file(filename:join([Janeiro, "edgetpu", "janeiro", "dev"]), <<"487:0\n">>),
        ok = file:write_file(filename:join([Janeiro, "edgetpu", "edgetpu-soc", "dev"]), <<"487:1\n">>),
        ok = file:make_symlink("../../../1ce00000.janeiro", filename:join([Janeiro, "edgetpu", "janeiro", "device"])),
        ok = file:make_symlink("../../../1ce00000.janeiro", filename:join([Janeiro, "edgetpu", "edgetpu-soc", "device"])),
        ok = file:make_symlink(DrvRoot, filename:join(Janeiro, "driver")),
        ok = file:make_symlink(filename:join(IommuRoot, "7"), filename:join(Janeiro, "iommu_group")),
        DevJaneiro = filename:join(DevRoot, "janeiro"),
        DevEdgetpu = filename:join(DevRoot, "edgetpu"),
        DevEdgetpuSoc = filename:join(DevRoot, "edgetpu-soc"),
        ok = file:write_file(DevJaneiro, <<>>),
        ok = file:change_mode(DevJaneiro, 8#660),
        ok = file:make_symlink(DevJaneiro, DevEdgetpu),
        ok = file:write_file(DevEdgetpuSoc, <<>>),
        ok = file:change_mode(DevEdgetpuSoc, 8#600),

        %% Tensor G1 (abrolhos): abrolhos + edgetpu-soc point to 1ce00000.abrolhos; uses /dev/abrolhos
        ok = file:write_file(filename:join([Abrolhos, "of_node", "compatible"]), <<"google,edgetpu-gs101", 0>>),
        ok = file:write_file(filename:join([Abrolhos, "of_node", "name"]), <<"abrolhos", 0>>),
        ok = file:write_file(filename:join(Abrolhos, "uevent"), <<
            "DRIVER=edgetpu_platform\n"
            "OF_NAME=abrolhos\n"
            "OF_COMPATIBLE_0=google,edgetpu-gs101\n"
        >>),
        ok = file:write_file(filename:join([Abrolhos, "power", "runtime_status"]), <<"active\n">>),
        ok = file:write_file(filename:join(Abrolhos, "firmware_version"), <<"1.0 abrolhos\n">>),
        ok = file:write_file(filename:join(Abrolhos, "firmware_type"), <<"prod\n">>),
        ok = file:write_file(filename:join([Abrolhos, "edgetpu", "abrolhos", "dev"]), <<"488:0\n">>),
        ok = file:write_file(filename:join([Abrolhos, "edgetpu", "edgetpu-soc", "dev"]), <<"488:1\n">>),
        ok = file:make_symlink("../../../1ce00000.abrolhos", filename:join([Abrolhos, "edgetpu", "abrolhos", "device"])),
        ok = file:make_symlink("../../../1ce00000.abrolhos", filename:join([Abrolhos, "edgetpu", "edgetpu-soc", "device"])),
        ok = file:make_symlink(DrvRoot, filename:join(Abrolhos, "driver")),
        ok = file:make_symlink(filename:join(IommuRoot, "6"), filename:join(Abrolhos, "iommu_group")),
        DevAbrolhos = filename:join(DevRoot, "abrolhos"),
        ok = file:write_file(DevAbrolhos, <<>>),
        ok = file:change_mode(DevAbrolhos, 8#660),

        %% Class symlinks for G2 (janeiro + edgetpu-soc) and G1 (abrolhos)
        ok = file:make_symlink("../../devices/platform/1ce00000.janeiro/edgetpu/edgetpu-soc",
                               filename:join(ClassRoot, "edgetpu-soc")),
        ok = file:make_symlink("../../devices/platform/1ce00000.janeiro/edgetpu/janeiro",
                               filename:join(ClassRoot, "janeiro")),
        ok = file:make_symlink("../../devices/platform/1ce00000.abrolhos/edgetpu/abrolhos",
                               filename:join(ClassRoot, "abrolhos")),

        %% Tensor G3 (rio): only edgetpu-soc class node + /dev/edgetpu-soc fallback + oversized fw attrs rejected
        ok = file:write_file(filename:join([Rio, "of_node", "compatible"]), <<"google,edgetpu-rio", 0>>),
        ok = file:write_file(filename:join([Rio, "of_node", "name"]), <<"rio", 0>>),
        ok = file:write_file(filename:join(Rio, "firmware_version"), binary:copy(<<"v">>, 256)),
        ok = file:write_file(filename:join(Rio, "firmware_type"), binary:copy(<<"t">>, 64)),
        ok = file:write_file(filename:join([Rio, "edgetpu", "edgetpu-soc", "dev"]), <<"489:1\n">>),
        ok = file:make_symlink("../../../1ce00000.rio", filename:join([Rio, "edgetpu", "edgetpu-soc", "device"])),
        ok = file:make_symlink(DrvRoot, filename:join(Rio, "driver")),
        ok = file:make_symlink(filename:join(IommuRoot, "8"), filename:join(Rio, "iommu_group")),
        ok = file:make_symlink("../../devices/platform/1ce00000.rio/edgetpu/edgetpu-soc",
                               filename:join(ClassRootRio, "edgetpu-soc")),
        DevRioSoc = filename:join(DevRootRio, "edgetpu-soc"),
        ok = file:write_file(DevRioSoc, <<>>),
        ok = file:change_mode(DevRioSoc, 8#660),

        %% Tensor G4 (zucca): unbound platform device matched via uevent OF_COMPATIBLE_0
        ok = file:write_file(filename:join(Zucca, "uevent"), <<
            "OF_NAME=zucca\n"
            "OF_COMPATIBLE_0=google,edgetpu-zucca\n"
            "OF_COMPATIBLE_N=1\n"
        >>),
        ok = file:write_file(filename:join([Zucca, "power", "runtime_status"]), <<"suspended\n">>),

        %% Negative controls (must never be detected as Edge TPU)
        ok = file:write_file(filename:join([Gxp, "of_node", "compatible"]), <<"google,gxp", 0>>),
        ok = file:write_file(filename:join([Aoc, "of_node", "compatible"]), <<"google,aoc", 0>>),
        ok = file:write_file(filename:join([FslRio, "of_node", "compatible"]), <<"fsl,rio", 0>>),
        ok = file:write_file(filename:join([FslRio, "of_node", "name"]), <<"rio", 0>>),

        %% Populate drivers/edgetpu_platform and bus/platform/devices
        ok = file:write_file(filename:join(DrvRoot, "bind"), <<>>),
        ok = file:make_symlink(Janeiro, filename:join(DrvRoot, "1ce00000.janeiro")),
        ok = file:make_symlink(Abrolhos, filename:join(DrvRoot, "1ce00000.abrolhos")),
        ok = file:make_symlink(Janeiro, filename:join(PlatDevs, "1ce00000.janeiro")),
        ok = file:make_symlink(Abrolhos, filename:join(PlatDevs, "1ce00000.abrolhos")),
        ok = file:make_symlink(Zucca, filename:join(PlatDevs, "1ce00000.zucca")),
        ok = file:make_symlink(Gxp, filename:join(PlatDevs, "1d000000.gxp")),
        ok = file:make_symlink(Aoc, filename:join(PlatDevs, "1e000000.aoc")),
        ok = file:make_symlink(FslRio, filename:join(PlatDevs, "1f000000.rio")),

        ResolveFun = fun silico_npu_linux_pure:resolve_realpath/1,
        {ClassDevs, ClassWarns, true} = silico_npu_linux_pure:probe_edgetpu_class_dir(ClassRoot, DevRoot, ResolveFun),
        {DrvDevs, DrvWarns, true} = silico_npu_linux_pure:probe_edgetpu_platform_driver_dir(DrvRoot, DevRoot, ResolveFun),
        {PlatFound, PlatWarns, true} = silico_npu_linux_pure:probe_platform_edgetpu_dir(PlatDevs, DevRoot, ResolveFun),
        ?assertEqual([], ClassWarns),
        ?assertEqual([], DrvWarns),
        ?assertEqual([], PlatWarns),
        %% ClassRoot had 3 entries (edgetpu-soc + janeiro -> 1ce00000.janeiro, abrolhos -> 1ce00000.abrolhos) -> 2 devices!
        ?assertEqual(2, length(ClassDevs)),
        %% PlatDevs had 6 entries, only 3 are Google Tensor Edge TPU (janeiro, abrolhos, zucca); gxp/aoc/fsl,rio excluded!
        ?assertEqual(3, length(PlatFound)),

        Snap = silico_npu:normalize_raw(#{
            os => linux,
            arch => aarch64,
            kernel_release => <<"6.1.0">>,
            complete => true,
            warnings => ClassWarns ++ DrvWarns ++ PlatWarns,
            raw_devices => ClassDevs ++ DrvDevs ++ PlatFound
        }, pure_erlang),
        Devs = maps:get(devices, Snap),
        ?assertEqual(3, length(Devs)),
        ByName = maps:from_list([{maps:get(name, D), D} || D <- Devs]),

        %% Verify Tensor G2 (janeiro) deduplicated cleanly
        DJ = maps:get(<<"janeiro">>, ByName),
        ?assertEqual(<<"Google">>, maps:get(vendor, DJ)),
        ?assertEqual(<<"edge-tpu">>, maps:get(family, DJ)),
        ?assertEqual(soc, maps:get(bus, DJ)),
        ?assertEqual(<<"edgetpu_platform">>, maps:get(driver, DJ)),
        ?assertEqual(<<"1.0">>, maps:get(driver_version, DJ)),
        ?assertEqual(ready, maps:get(state, DJ)),
        ?assertEqual(list_to_binary(DevEdgetpu), maps:get(device_path, DJ)),
        ?assertEqual(true, maps:get(accessible, DJ)),
        ?assertEqual([7], maps:get(iommu_groups, DJ)),
        DJDetails = maps:get(details, DJ),
        ?assertEqual(<<"edgetpu">>, maps:get(<<"linux.subsystem">>, DJDetails)),
        ?assertEqual(487, maps:get(<<"linux.dev_major">>, DJDetails)),
        ?assertEqual(0, maps:get(<<"linux.dev_minor">>, DJDetails)),
        ?assertEqual(<<"google,darwinn">>, maps:get(<<"dt.compatible">>, DJDetails)),
        ?assertEqual(<<"1.0 vii=2 kci=3 cl=100000000">>, maps:get(<<"edgetpu.firmware_version">>, DJDetails)),
        ?assertEqual(<<"prod">>, maps:get(<<"edgetpu.firmware_type">>, DJDetails)),
        ?assertEqual(<<"suspended">>, maps:get(<<"linux.power_runtime_status">>, DJDetails)),

        %% Verify Tensor G1 (abrolhos) uses /dev/abrolhos (does not steal /dev/edgetpu -> /dev/janeiro)
        DA = maps:get(<<"abrolhos">>, ByName),
        ?assertEqual(<<"Google">>, maps:get(vendor, DA)),
        ?assertEqual(<<"edge-tpu">>, maps:get(family, DA)),
        ?assertEqual(<<"edgetpu_platform">>, maps:get(driver, DA)),
        ?assertEqual(list_to_binary(DevAbrolhos), maps:get(device_path, DA)),
        ?assertEqual(true, maps:get(accessible, DA)),
        ?assertEqual([6], maps:get(iommu_groups, DA)),
        ?assertEqual(<<"google,edgetpu-gs101">>, maps:get(<<"dt.compatible">>, maps:get(details, DA))),
        ?assertEqual(488, maps:get(<<"linux.dev_major">>, maps:get(details, DA))),

        %% Verify Tensor G4 (zucca) unbound platform device
        DZ = maps:get(<<"zucca">>, ByName),
        ?assertEqual(<<"Google">>, maps:get(vendor, DZ)),
        ?assertEqual(<<"edge-tpu">>, maps:get(family, DZ)),
        ?assertEqual(soc, maps:get(bus, DZ)),
        ?assertEqual(unknown, maps:get(state, DZ)),
        ?assertNot(maps:is_key(driver, DZ)),
        ?assertNot(maps:is_key(device_path, DZ)),
        ?assertNot(maps:is_key(accessible, DZ)),
        ?assertEqual(<<"google,edgetpu-zucca">>, maps:get(<<"dt.compatible">>, maps:get(details, DZ))),

        %% Verify Tensor G3 (rio) /dev/edgetpu-soc fallback and bounded firmware attr rejection
        {[RioRaw], [], true} = silico_npu_linux_pure:probe_edgetpu_class_dir(ClassRootRio, DevRootRio, ResolveFun),
        [DR] = maps:get(devices, silico_npu:normalize_raw(#{os => linux, arch => aarch64, raw_devices => [RioRaw]}, pure_erlang)),
        ?assertEqual(<<"rio">>, maps:get(name, DR)),
        ?assertEqual(<<"Google">>, maps:get(vendor, DR)),
        ?assertEqual(<<"edge-tpu">>, maps:get(family, DR)),
        ?assertEqual(<<"edgetpu_platform">>, maps:get(driver, DR)),
        ?assertEqual(list_to_binary(DevRioSoc), maps:get(device_path, DR)),
        ?assertEqual(true, maps:get(accessible, DR)),
        ?assertEqual([8], maps:get(iommu_groups, DR)),
        ?assertEqual(489, maps:get(<<"linux.dev_major">>, maps:get(details, DR))),
        ?assertEqual(1, maps:get(<<"linux.dev_minor">>, maps:get(details, DR))),
        ?assertNot(maps:is_key(<<"edgetpu.firmware_version">>, maps:get(details, DR))),
        ?assertNot(maps:is_key(<<"edgetpu.firmware_type">>, maps:get(details, DR))),

        %% Verify missing device node warning + accessible invariant
        {[RioMissRaw], RioMissWarns, true} =
            silico_npu_linux_pure:probe_edgetpu_class_dir(ClassRootRio, DevRootEmpty, ResolveFun),
        ?assertEqual([list_to_binary("missing_device_node:" ++ filename:join(DevRootEmpty, "rio"))], RioMissWarns),
        [DRMiss] = maps:get(devices, silico_npu:normalize_raw(#{
            os => linux, arch => aarch64, warnings => RioMissWarns, raw_devices => [RioMissRaw]
        }, pure_erlang)),
        ?assertNot(maps:is_key(device_path, DRMiss)),
        ?assertNot(maps:is_key(accessible, DRMiss)),

        %% Verify unreadable class subdir fallback (simulating restricted sysfs SELinux traversal)
        JaneiroSub = filename:join(Janeiro, "edgetpu"),
        ok = file:change_mode(JaneiroSub, 8#000),
        try
            {ok, JaneiroReal} = ResolveFun(Janeiro),
            ?assertEqual({ok, JaneiroReal},
                         silico_npu_linux_pure:resolve_edgetpu_class_phys_dir(
                             filename:join(ClassRoot, "edgetpu-soc"), ResolveFun)),
            ?assertEqual({ok, JaneiroReal},
                         silico_npu_linux_pure:resolve_edgetpu_class_phys_dir(
                             filename:join(ClassRoot, "janeiro"), ResolveFun))
        after
            _ = file:change_mode(JaneiroSub, 8#755)
        end,

        %% Verify normalizer-level deduplication when raw edgetpu-soc and janeiro share one id
        RawUnDeduped = [
            #{
                id => <<"/sys/devices/platform/1ce00000.janeiro">>,
                name => <<"edgetpu-soc">>,
                bus => soc,
                phase => 1,
                state => ready,
                device_path => <<"/dev/edgetpu-soc">>,
                accessible => false,
                details => #{<<"linux.subsystem">> => <<"edgetpu">>}
            },
            #{
                id => <<"/sys/devices/platform/1ce00000.janeiro">>,
                name => <<"janeiro">>,
                bus => soc,
                phase => 1,
                driver => <<"edgetpu_platform">>,
                state => ready,
                device_path => <<"/dev/edgetpu">>,
                accessible => true,
                iommu_groups => [7],
                details => #{
                    <<"linux.subsystem">> => <<"edgetpu">>,
                    <<"dt.compatible">> => <<"google,darwinn">>,
                    <<"edgetpu.firmware_version">> => <<"1.0 vii=2 kci=3">>,
                    <<"edgetpu.firmware_type">> => <<"prod">>
                }
            }
        ],
        lists:foreach(
            fun(Order) ->
                [Merged] = maps:get(devices, silico_npu:normalize_raw(#{
                    os => linux, arch => aarch64, raw_devices => Order
                }, nif)),
                ?assertEqual(<<"janeiro">>, maps:get(name, Merged)),
                ?assertEqual(<<"Google">>, maps:get(vendor, Merged)),
                ?assertEqual(<<"edge-tpu">>, maps:get(family, Merged)),
                ?assertEqual(soc, maps:get(bus, Merged)),
                ?assertEqual(<<"edgetpu_platform">>, maps:get(driver, Merged)),
                ?assertEqual(<<"/dev/edgetpu">>, maps:get(device_path, Merged)),
                ?assertEqual(true, maps:get(accessible, Merged)),
                ?assertEqual([7], maps:get(iommu_groups, Merged))
            end,
            [RawUnDeduped, lists:reverse(RawUnDeduped)]
        ),

        %% Source-level parity guard confirming C NIF implements all Google Tensor Edge TPU probes
        CPath = filename:join(["c_src", "silico_npu_nif.c"]),
        case filelib:is_regular(CPath) of
            false ->
                ok;
            true ->
                {ok, CBin} = file:read_file(CPath),
                ?assertNotEqual(nomatch, binary:match(CBin, <<"probe_linux_edgetpu_class(">>)),
                ?assertNotEqual(nomatch, binary:match(CBin, <<"probe_linux_edgetpu_platform_driver(">>)),
                ?assertNotEqual(nomatch, binary:match(CBin, <<"probe_linux_platform_edgetpu(">>)),
                ?assertNotEqual(nomatch, binary:match(CBin, <<"is_google_edgetpu_compatible_str(">>)),
                ?assertNotEqual(nomatch, binary:match(CBin, <<"is_google_edgetpu_driver(">>)),
                ?assertNotEqual(nomatch, binary:match(CBin, <<"is_google_edgetpu_node_name(">>))
        end
    after
        _ = file:del_dir_r(TmpRoot)
    end.

is_effective_root() ->
    case os:type() of
        {unix, _} -> string:trim(os:cmd("id -u")) =:= "0";
        _ -> false
    end.

extract_c_fn_body(Bin, StartMarker, EndMarker) ->
    {SPos, _} = binary:match(Bin, StartMarker),
    AfterStart = binary:part(Bin, SPos, byte_size(Bin) - SPos),
    {EPos, _} = binary:match(AfterStart, EndMarker),
    Body0 = binary:part(AfterStart, 0, EPos),
    Body1 = re:replace(Body0, <<"/\\*.*?\\*/">>, <<>>, [global, dotall, {return, binary}]),
    re:replace(Body1, <<"//[^\n]*">>, <<>>, [global, {return, binary}]).

extract_c_usb_ids(CBin) ->
    Body = extract_c_fn_body(CBin, <<"static int is_known_npu_usb(">>, <<"return 0;">>),
    Clauses = binary:split(Body, <<"return 1;">>, [global]),
    lists:usort(lists:flatmap(
        fun(Clause) ->
            case re:run(Clause, <<"\\bvid == 0x([0-9a-fA-F]+)u">>, [{capture, [1], list}]) of
                {match, [VidHex]} ->
                    Vid = list_to_integer(VidHex, 16),
                    case re:run(Clause, <<"\\bpid == 0x([0-9a-fA-F]+)u">>, [global, {capture, [1], list}]) of
                        {match, Pids} -> [{Vid, list_to_integer(P, 16)} || [P] <- Pids];
                        nomatch -> []
                    end;
                nomatch ->
                    []
            end
        end,
        Clauses
    )).

extract_c_pci_ids(CBin) ->
    Body = extract_c_fn_body(CBin, <<"static int is_known_npu_pci(">>, <<"return 0;">>),
    Blocks = tl(binary:split(Body, <<"if (vid == 0x">>, [global])),
    lists:usort(lists:flatmap(
        fun(Block) ->
            {match, [VidHex]} = re:run(Block, <<"^([0-9a-fA-F]+)u">>, [{capture, [1], list}]),
            Vid = list_to_integer(VidHex, 16),
            Rules = binary:split(Block, <<"return 1;">>, [global]),
            lists:flatmap(
                fun(Rule) ->
                    case re:run(Rule, <<"\\bdid == 0x([0-9a-fA-F]+)u">>, [global, {capture, [1], list}]) of
                        nomatch ->
                            [];
                        {match, Dids} ->
                            case re:run(Rule, <<"\\bsdid == 0x([0-9a-fA-F]+)u">>, [global, {capture, [1], list}]) of
                                {match, Sdids} ->
                                    [{Vid, list_to_integer(D, 16), list_to_integer(S, 16)}
                                     || [D] <- Dids, [S] <- Sdids];
                                nomatch ->
                                    [{Vid, list_to_integer(D, 16), any} || [D] <- Dids]
                            end
                    end
                end,
                Rules
            )
        end,
        Blocks
    )).

extract_erl_usb_ids(IdsBin) ->
    {match, Matches} = re:run(
        IdsBin,
        <<"^is_known_npu_usb\\(16#([0-9a-fA-F]+),\\s*16#([0-9a-fA-F]+)\\) -> true;">>,
        [global, multiline, {capture, [1, 2], list}]
    ),
    lists:usort([{list_to_integer(V, 16), list_to_integer(P, 16)} || [V, P] <- Matches]).

extract_erl_pci_ids(IdsBin) ->
    Lines = binary:split(IdsBin, <<"\n">>, [global]),
    lists:usort(lists:flatmap(
        fun(Line) ->
            case re:run(Line, <<"^is_known_npu_pci\\(16#([0-9a-fA-F]+),\\s*16#([0-9a-fA-F]+),\\s*S\\)\\s+when\\s+(.+)\\s+-> true;">>, [{capture, [1, 2, 3], list}]) of
                {match, [V, D, Guard]} ->
                    {match, Ss} = re:run(Guard, <<"S =:= 16#([0-9a-fA-F]+)">>, [global, {capture, [1], list}]),
                    [{list_to_integer(V, 16), list_to_integer(D, 16), list_to_integer(S, 16)} || [S] <- Ss];
                nomatch ->
                    case re:run(Line, <<"^is_known_npu_pci\\(16#([0-9a-fA-F]+),\\s*16#([0-9a-fA-F]+),\\s*_\\)\\s+-> true;">>, [{capture, [1, 2], list}]) of
                        {match, [V, D]} ->
                            [{list_to_integer(V, 16), list_to_integer(D, 16), any}];
                        nomatch ->
                            case re:run(Line, <<"^is_known_npu_pci\\(16#([0-9a-fA-F]+),\\s*D,\\s*_\\)\\s+when\\s+(.+)\\s+-> true;">>, [{capture, [1, 2], list}]) of
                                {match, [V, Guard]} ->
                                    {match, Ds} = re:run(Guard, <<"D =:= 16#([0-9a-fA-F]+)">>, [global, {capture, [1], list}]),
                                    [{list_to_integer(V, 16), list_to_integer(D, 16), any} || [D] <- Ds];
                                nomatch ->
                                    []
                            end
                    end
            end
        end,
        Lines
    )).

extract_norm_usb_ids(NormBin) ->
    {match, Matches} = re:run(
        NormBin,
        <<"^classify_by_usb\\(#\\{vendor_id := 16#([0-9a-fA-F]+), product_id := 16#([0-9a-fA-F]+)\\}\\)">>,
        [global, multiline, {capture, [1, 2], list}]
    ),
    lists:usort([{list_to_integer(V, 16), list_to_integer(P, 16)} || [V, P] <- Matches]).

extract_norm_pci_ids(NormBin) ->
    Body = extract_c_fn_body(NormBin, <<"classify_by_pci(#{">>, <<"classify_by_driver_and_fw(">>),
    Clauses = binary:split(Body, <<";\n">>, [global]),
    lists:usort(lists:flatmap(
        fun(Clause) ->
            case re:run(Clause, <<"vendor_id := 16#([0-9a-fA-F]+), device_id := 16#([0-9a-fA-F]+), subsystem_device_id := 16#([0-9a-fA-F]+)">>, [{capture, [1, 2, 3], list}]) of
                {match, [V, D, S]} ->
                    [{list_to_integer(V, 16), list_to_integer(D, 16), list_to_integer(S, 16)}];
                nomatch ->
                    case re:run(Clause, <<"vendor_id := 16#([0-9a-fA-F]+), device_id := 16#([0-9a-fA-F]+)">>, [{capture, [1, 2], list}]) of
                        {match, [V, D]} ->
                            Vid = list_to_integer(V, 16),
                            Did = list_to_integer(D, 16),
                            case {Vid, Did} of
                                {16#1ae0, 16#0027} -> [];
                                _ -> [{Vid, Did, 0}]
                            end;
                        nomatch ->
                            case re:run(Clause, <<"vendor_id := 16#([0-9a-fA-F]+), device_id := D\\}\\)\n\\s+when\\s+([^\n]+)">>, [{capture, [1, 2], list}]) of
                                {match, [V, Guard]} ->
                                    {match, Ds} = re:run(Guard, <<"D =:= 16#([0-9a-fA-F]+)">>, [global, {capture, [1], list}]),
                                    [{list_to_integer(V, 16), list_to_integer(D, 16), 0} || [D] <- Ds];
                                nomatch ->
                                    []
                            end
                    end
            end
        end,
        Clauses
    )).

fetch_nif_helper_test() ->
    ScriptPath = filename:join(["scripts", "fetch_nif.erl"]),
    case filelib:is_regular(ScriptPath) of
        false ->
            ok;
        true ->
            {ok, SrcBin} = file:read_file(ScriptPath),
            [_Shebang | RestLines] = binary:split(SrcBin, <<"\n">>, [global]),
            CleanSrc = iolist_to_binary(lists:join(<<"\n">>, [Line || Line <- RestLines, not is_escript_pragma(Line)])),
            TmpDir = filename:join(tmp_base_dir(), "silico_npu_fetch_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
            ok = filelib:ensure_dir(filename:join(TmpDir, "x")),
            TmpSrc = filename:join(TmpDir, "fetch_nif.erl"),
            ok = file:write_file(TmpSrc, CleanSrc),
            try
                {ok, fetch_nif, BeamBin} = compile:file(TmpSrc, [binary, return_errors]),
                {module, fetch_nif} = code:load_binary(fetch_nif, TmpSrc, BeamBin),
                ?assertEqual({ok, "aarch64-apple-darwin"}, fetch_nif:detect_target({{unix, darwin}, none}, "aarch64-apple-darwin25.0")),
                ?assertEqual({ok, "x86_64-linux-gnu"}, fetch_nif:detect_target({{unix, linux}, gnu}, "x86_64-pc-linux-gnu")),
                ?assertEqual({ok, "aarch64-linux-musl"}, fetch_nif:detect_target({{unix, linux}, musl}, "aarch64-alpine-linux-musl")),
                ?assertEqual(true, fetch_nif:nif_abi_compatible("2.16")),
                ?assertEqual(true, fetch_nif:nif_abi_compatible("2.17")),
                ?assertEqual(false, fetch_nif:nif_abi_compatible("2.15")),
                ?assertEqual(true, fetch_nif:host_bypassed("github.com", "localhost,.github.com")),
                ?assertEqual(false, fetch_nif:host_bypassed("notgithub.com", "github.com")),
                ?assertEqual(false, fetch_nif:is_cross_compiling(#{})),
                ?assertEqual(false, fetch_nif:is_cross_compiling(#{mix_target => "host"})),
                ?assertEqual(true, fetch_nif:is_cross_compiling(#{crosscompile => "aarch64-nerves-linux-gnu"})),
                ?assertEqual(true, fetch_nif:is_cross_compiling(#{nerves_sdk_sysroot => "/opt/nerves/sysroot"})),
                ?assertEqual(true, fetch_nif:is_cross_compiling(#{nerves_system => "/opt/nerves/system"})),
                ?assertEqual(true, fetch_nif:is_cross_compiling(#{rebar_target_arch => "aarch64-nerves-linux-gnu"})),
                ?assertEqual(true, fetch_nif:is_cross_compiling(#{mix_target => "rpi5"}))
            after
                _ = code:purge(fetch_nif),
                _ = code:delete(fetch_nif),
                _ = file:del_dir_r(TmpDir)
            end
    end.

is_escript_pragma(<<"%%!", _/binary>>) -> true;
is_escript_pragma(_) -> false.

to_hex(Bin) ->
    [io_lib:format("~2.16.0b", [B]) || <<B:8>> <= Bin].

tmp_base_dir() ->
    case os:getenv("TMPDIR") of
        false -> "/tmp";
        "" -> "/tmp";
        D -> D
    end.
