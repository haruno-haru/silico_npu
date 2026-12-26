-module(silico_npu_normalize).

-export([
    normalize/2,
    capabilities/1,
    format_devices/1,
    detect_host/0,
    detect_arch/1,
    parse_pci_link_speed_mts/1,
    parse_usb_speed_bps/1,
    parse_usb_version_bcd/1
]).

-define(SNAPSHOT_VSN, 1).

-spec normalize(map(), nif | pure_erlang) -> map().
normalize(Raw, Method) when is_map(Raw) ->
    HostFallback = detect_host(),
    Os = maps:get(os, Raw, maps:get(os, HostFallback)),
    Arch = maps:get(arch, Raw, maps:get(arch, HostFallback)),
    KernelRelease = opt_nonempty_bin(maps:get(kernel_release, Raw, undefined)),
    Complete = maps:get(complete, Raw, true) =:= true,
    Warnings = lists:usort([W || W <- maps:get(warnings, Raw, []), is_binary(W), byte_size(W) > 0]),
    RawDevices = maps:get(raw_devices, Raw, []),
    Devices = normalize_devices(RawDevices),
    Host = strip_undefined(#{
        os => Os,
        arch => Arch,
        kernel_release => KernelRelease
    }),
    Probe = #{
        method => Method,
        complete => Complete,
        warnings => Warnings
    },
    #{
        vsn => ?SNAPSHOT_VSN,
        probe => Probe,
        host => Host,
        devices => Devices
    }.

%% ---------------- Two-Phase Normalization & Deduplication ----------------

normalize_devices(RawDevices) ->
    Phase1 = [D || D <- RawDevices, maps:get(phase, D, 1) =:= 1],
    Phase2 = [D || D <- RawDevices, maps:get(phase, D, 1) =/= 1],

    {MergedP1, ClaimedSet, ClaimedList} = lists:foldl(
        fun(RawDev, {AccMap, Set0, List0}) ->
            Norm = normalize_device(RawDev),
            Key = device_dedup_key(Norm),
            AccMap2 =
                case maps:find(Key, AccMap) of
                    {ok, Existing} -> AccMap#{Key => merge_devices(Existing, Norm)};
                    error -> AccMap#{Key => Norm}
                end,
            ExtraClaimed = [
                P || P <- maps:get(claimed_paths, RawDev, []),
                     is_binary(P), byte_size(P) > 0
            ],
            AllPaths =
                case maps:get(id, Norm, undefined) of
                    Id when is_binary(Id), byte_size(Id) > 0 -> [Id | ExtraClaimed];
                    _ -> ExtraClaimed
                end,
            {Set1, List1} = lists:foldl(
                fun(P, {S, L}) ->
                    case sets:is_element(P, S) of
                        true -> {S, L};
                        false -> {sets:add_element(P, S), [P | L]}
                    end
                end,
                {Set0, List0},
                AllPaths
            ),
            {AccMap2, Set1, List1}
        end,
        {#{}, sets:new(), []},
        Phase1
    ),

    MergedAll = lists:foldl(
        fun(RawDev, AccMap) ->
            Norm = normalize_device(RawDev),
            case is_claimed(maps:get(id, Norm, undefined), ClaimedSet, ClaimedList) of
                true ->
                    AccMap;
                false ->
                    Key = device_dedup_key(Norm),
                    case maps:find(Key, AccMap) of
                        {ok, Existing} -> AccMap#{Key => merge_devices(Existing, Norm)};
                        error -> AccMap#{Key => Norm}
                    end
            end
        end,
        MergedP1,
        Phase2
    ),

    Devs = maps:values(MergedAll),
    lists:sort(
        fun(A, B) ->
            {maps:get(id, A, <<>>), maps:get(name, A, <<>>)} =<
                {maps:get(id, B, <<>>), maps:get(name, B, <<>>)}
        end,
        Devs
    ).

device_dedup_key(Dev) ->
    case maps:get(id, Dev, undefined) of
        Id when is_binary(Id), byte_size(Id) > 0 ->
            {id, Id};
        _ ->
            {name, maps:get(name, Dev, <<>>), maps:get(bus, Dev, unknown)}
    end.

is_claimed(undefined, _Set, _List) ->
    false;
is_claimed(Id, Set, List) when is_binary(Id) ->
    sets:is_element(Id, Set) orelse
        lists:any(
            fun(Claimed) ->
                CLen = byte_size(Claimed),
                byte_size(Id) > CLen andalso
                    binary:part(Id, 0, CLen) =:= Claimed andalso
                    binary:at(Id, CLen) =:= $/
            end,
            List
        ).

merge_devices(A, B) ->
    %% Prefer primary non-secure device_path and preserve richer metadata.
    {DevPath, Accessible} = pick_device_path(A, B),
    Groups = lists:usort(maps:get(iommu_groups, A, []) ++ maps:get(iommu_groups, B, [])),
    Details = maps:merge(maps:get(details, B, #{}), maps:get(details, A, #{})),
    Base = #{
        id => first_defined([maps:get(id, A, undefined), maps:get(id, B, undefined)]),
        name => pick_device_name(maps:get(name, A, undefined), maps:get(name, B, undefined)),
        vendor => first_defined([maps:get(vendor, A, undefined), maps:get(vendor, B, undefined)]),
        family => first_defined([maps:get(family, A, undefined), maps:get(family, B, undefined)]),
        architecture => first_defined([maps:get(architecture, A, undefined), maps:get(architecture, B, undefined)]),
        model => first_defined([maps:get(model, A, undefined), maps:get(model, B, undefined)]),
        bus => pick_bus(maps:get(bus, A, unknown), maps:get(bus, B, unknown)),
        driver => first_defined([maps:get(driver, A, undefined), maps:get(driver, B, undefined)]),
        driver_version => first_defined([maps:get(driver_version, A, undefined), maps:get(driver_version, B, undefined)]),
        state => pick_state(maps:get(state, A, unknown), maps:get(state, B, unknown)),
        device_path => DevPath,
        accessible => Accessible,
        cores => first_defined([maps:get(cores, A, undefined), maps:get(cores, B, undefined)]),
        min_freq_khz => first_defined([maps:get(min_freq_khz, A, undefined), maps:get(min_freq_khz, B, undefined)]),
        max_freq_khz => first_defined([maps:get(max_freq_khz, A, undefined), maps:get(max_freq_khz, B, undefined)]),
        cur_freq_khz => first_defined([maps:get(cur_freq_khz, A, undefined), maps:get(cur_freq_khz, B, undefined)]),
        numa_node => first_defined([maps:get(numa_node, A, undefined), maps:get(numa_node, B, undefined)]),
        iommu_groups => Groups,
        pci => first_defined([maps:get(pci, A, undefined), maps:get(pci, B, undefined)]),
        usb => first_defined([maps:get(usb, A, undefined), maps:get(usb, B, undefined)]),
        details => Details
    },
    strip_undefined(Base).

pick_device_name(<<"edgetpu-soc">>, B) when is_binary(B), byte_size(B) > 0, B =/= <<"edgetpu-soc">> ->
    B;
pick_device_name(A, B) ->
    first_defined([A, B]).

pick_device_path(A, B) ->
    PA = maps:get(device_path, A, undefined),
    PB = maps:get(device_path, B, undefined),
    case {PA, PB} of
        {undefined, undefined} -> {undefined, undefined};
        {P, undefined} -> {P, maps:get(accessible, A, undefined)};
        {undefined, P} -> {P, maps:get(accessible, B, undefined)};
        {P1, P2} ->
            PreferSecond =
                (is_secondary_dev_path(P1) andalso not is_secondary_dev_path(P2)) orelse
                    (P2 =:= <<"/dev/edgetpu">> andalso P1 =/= <<"/dev/edgetpu">>),
            case PreferSecond of
                true -> {P2, maps:get(accessible, B, undefined)};
                false -> {P1, maps:get(accessible, A, undefined)}
            end
    end.

is_secondary_dev_path(Path) when is_binary(Path) ->
    binary:match(Path, <<"-secure">>) =/= nomatch orelse
        binary:match(Path, <<"/dev/dri/card">>) =/= nomatch orelse
        Path =:= <<"/dev/edgetpu-soc">>.

pick_bus(unknown, B) -> B;
pick_bus(A, _B) -> A.

pick_state(unknown, B) -> B;
pick_state(A, _B) -> A.

normalize_device(Raw) ->
    Pci = normalize_pci(maps:get(pci, Raw, undefined)),
    Usb = normalize_usb(maps:get(usb, Raw, undefined)),
    Details = sanitize_details(maps:get(details, Raw, #{})),
    Driver = opt_nonempty_bin(maps:get(driver, Raw, undefined)),
    DriverVersion = opt_nonempty_bin(maps:get(driver_version, Raw, undefined)),
    {InferredVendor, InferredFamily, InferredModel, InferredState} =
        classify_device(Raw, Pci, Usb, Driver, Details),

    Vendor = first_defined([opt_nonempty_bin(maps:get(vendor, Raw, undefined)), InferredVendor]),
    Family = first_defined([opt_nonempty_bin(maps:get(family, Raw, undefined)), InferredFamily]),
    Architecture = opt_nonempty_bin(maps:get(architecture, Raw, undefined)),
    Model = first_defined([opt_nonempty_bin(maps:get(model, Raw, undefined)), InferredModel]),
    RawState = normalize_state(maps:get(state, Raw, unknown)),
    State =
        case {RawState, InferredState} of
            {unknown, S} when S =/= unknown -> S;
            {S, _} -> S
        end,

    %% Invariant: accessible is present if and only if device_path is present.
    DevPath = opt_nonempty_bin(maps:get(device_path, Raw, undefined)),
    Accessible =
        case DevPath of
            undefined ->
                undefined;
            _ ->
                case maps:get(accessible, Raw, undefined) of
                    true -> true;
                    false -> false;
                    _ -> undefined
                end
        end,

    IommuGroups = lists:usort([
        G || G <- maps:get(iommu_groups, Raw, []),
             is_integer(G), G >= 0
    ]),

    strip_undefined(#{
        id => opt_nonempty_bin(maps:get(id, Raw, undefined)),
        name => first_defined([opt_nonempty_bin(maps:get(name, Raw, undefined)), <<"unknown">>]),
        vendor => Vendor,
        family => Family,
        architecture => Architecture,
        model => Model,
        bus => normalize_bus(maps:get(bus, Raw, unknown)),
        driver => Driver,
        driver_version => DriverVersion,
        state => State,
        device_path => DevPath,
        accessible => Accessible,
        cores => opt_pos_int(maps:get(cores, Raw, undefined)),
        min_freq_khz => opt_pos_int(maps:get(min_freq_khz, Raw, undefined)),
        max_freq_khz => opt_pos_int(maps:get(max_freq_khz, Raw, undefined)),
        cur_freq_khz => opt_pos_int(maps:get(cur_freq_khz, Raw, undefined)),
        numa_node => opt_non_neg_int(maps:get(numa_node, Raw, undefined)),
        iommu_groups => IommuGroups,
        pci => Pci,
        usb => Usb,
        details => Details
    }).

normalize_bus(soc) -> soc;
normalize_bus(pci) -> pci;
normalize_bus(usb) -> usb;
normalize_bus(_) -> unknown.

normalize_state(ready) -> ready;
normalize_state(needs_firmware) -> needs_firmware;
normalize_state(offline) -> offline;
normalize_state(crashed) -> crashed;
normalize_state(_) -> unknown.

%% ---------------- Static Hardware ID / Driver Classification ----------------

classify_device(Raw, Pci, Usb, Driver, Details) ->
    IoClass = maps:get(<<"iokit.class">>, Details, undefined),
    DtCompat = maps:get(<<"dt.compatible">>, Details, undefined),
    AcpiHid = maps:get(<<"acpi.hid">>, Details, undefined),
    Subsys = maps:get(<<"linux.subsystem">>, Details, undefined),
    RprocName = maps:get(<<"remoteproc.name">>, Details, undefined),
    case IoClass of
        <<"H11ANEIn">> ->
            {<<"Apple">>, <<"ane">>, undefined, unknown};
        _ ->
            case classify_by_usb(Usb) of
                {ok, Res} ->
                    Res;
                error ->
                    case classify_by_pci(Pci) of
                        {ok, Res} ->
                            Res;
                        error ->
                            classify_by_driver_and_fw(Raw, Driver, DtCompat, AcpiHid, Subsys, RprocName)
                    end
            end
    end.

classify_by_usb(#{vendor_id := 16#1a6e, product_id := 16#089a}) ->
    {ok, {<<"Google">>, <<"edge-tpu">>, <<"usb-accelerator">>, needs_firmware}};
classify_by_usb(#{vendor_id := 16#18d1, product_id := 16#9302}) ->
    {ok, {<<"Google">>, <<"edge-tpu">>, <<"usb-accelerator">>, ready}};
classify_by_usb(#{vendor_id := 16#03e7, product_id := 16#2150}) ->
    {ok, {<<"Intel">>, <<"movidius">>, undefined, needs_firmware}};
classify_by_usb(#{vendor_id := 16#03e7, product_id := 16#2485}) ->
    {ok, {<<"Intel">>, <<"movidius">>, undefined, needs_firmware}};
classify_by_usb(#{vendor_id := 16#03e7, product_id := 16#f63b}) ->
    {ok, {<<"Intel">>, <<"movidius">>, undefined, ready}};
classify_by_usb(#{vendor_id := 16#2207, product_id := 16#1808}) ->
    {ok, {<<"Rockchip">>, <<"rknpu">>, undefined, ready}};
classify_by_usb(_) ->
    error.

classify_by_pci(#{vendor_id := 16#1e60, device_id := 16#2864}) ->
    %% Shared PCI ID for Hailo-8 and Hailo-8L: never guess SKU model.
    {ok, {<<"Hailo">>, <<"hailo-8">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1e60, device_id := 16#45c4}) ->
    {ok, {<<"Hailo">>, <<"hailo-10">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1e60, device_id := 16#43a2}) ->
    {ok, {<<"Hailo">>, <<"hailo-15">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1e60}) ->
    {ok, {<<"Hailo">>, <<"hailo">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1ac1, device_id := 16#089a}) ->
    {ok, {<<"Google">>, <<"edge-tpu">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1ae0, device_id := 16#0027, subsystem_device_id := 16#004e}) ->
    {ok, {<<"Google">>, <<"cloud-tpu">>, <<"tpu-v2">>, unknown}};
classify_by_pci(#{vendor_id := 16#1ae0, device_id := 16#0027, subsystem_device_id := 16#004f}) ->
    {ok, {<<"Google">>, <<"cloud-tpu">>, <<"tpu-v3">>, unknown}};
classify_by_pci(#{vendor_id := 16#1ae0, device_id := 16#0027}) ->
    {ok, {<<"Google">>, <<"cloud-tpu">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1ae0, device_id := 16#005e}) ->
    {ok, {<<"Google">>, <<"cloud-tpu">>, <<"tpu-v4">>, unknown}};
classify_by_pci(#{vendor_id := 16#1ae0, device_id := 16#0062}) ->
    {ok, {<<"Google">>, <<"cloud-tpu">>, <<"tpu-v5p">>, unknown}};
classify_by_pci(#{vendor_id := 16#1ae0, device_id := 16#0063}) ->
    {ok, {<<"Google">>, <<"cloud-tpu">>, <<"tpu-v5e">>, unknown}};
classify_by_pci(#{vendor_id := 16#1ae0, device_id := 16#006f}) ->
    {ok, {<<"Google">>, <<"cloud-tpu">>, <<"tpu-v6e">>, unknown}};
classify_by_pci(#{vendor_id := 16#1ae0, device_id := 16#0076}) ->
    {ok, {<<"Google">>, <<"cloud-tpu">>, <<"tpu-7x">>, unknown}};
classify_by_pci(#{vendor_id := 16#8086, device_id := D})
  when D =:= 16#7d1d; D =:= 16#643e; D =:= 16#ad1d; D =:= 16#b03e; D =:= 16#fd3e; D =:= 16#d71d ->
    {ok, {<<"Intel">>, <<"intel-npu">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1022, device_id := D})
  when D =:= 16#1502; D =:= 16#17f0; D =:= 16#17f2; D =:= 16#17f3; D =:= 16#1b0b; D =:= 16#1b0c ->
    {ok, {<<"AMD">>, <<"amd-xdna">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#17cb, device_id := D})
  when D =:= 16#a100; D =:= 16#a080; D =:= 16#a110; D =:= 16#a111 ->
    {ok, {<<"Qualcomm">>, <<"qualcomm-ai">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1fe9, device_id := D})
  when D =:= 16#0100; D =:= 16#0101 ->
    {ok, {<<"MemryX">>, <<"memryx">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1f9d, device_id := D})
  when D =:= 16#1100; D =:= 16#11aa; D =:= 16#0001 ->
    {ok, {<<"Axelera">>, <<"metis">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1da3, device_id := 16#0001}) ->
    {ok, {<<"Intel">>, <<"habana">>, <<"goya">>, unknown}};
classify_by_pci(#{vendor_id := 16#1da3}) ->
    {ok, {<<"Intel">>, <<"gaudi">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1e52, device_id := 16#faca}) ->
    {ok, {<<"Tenstorrent">>, <<"grayskull">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1e52, device_id := 16#401e}) ->
    {ok, {<<"Tenstorrent">>, <<"wormhole">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1e52, device_id := 16#b140}) ->
    {ok, {<<"Tenstorrent">>, <<"blackhole">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1e52}) ->
    {ok, {<<"Tenstorrent">>, <<"tenstorrent">>, undefined, unknown}};
classify_by_pci(#{vendor_id := 16#1d87, device_id := 16#1808}) ->
    {ok, {<<"Rockchip">>, <<"rknpu">>, undefined, unknown}};
classify_by_pci(_) ->
    error.

classify_by_driver_and_fw(Raw, Driver, DtCompat, AcpiHid, Subsys, RprocName) ->
    case Driver of
        <<"rocket">> -> {<<"Rockchip">>, <<"rknpu">>, undefined, unknown};
        <<"rknpu">> -> {<<"Rockchip">>, <<"rknpu">>, undefined, unknown};
        <<"RKNPU">> -> {<<"Rockchip">>, <<"rknpu">>, undefined, unknown};
        <<"hailo">> -> {<<"Hailo">>, <<"hailo">>, undefined, unknown};
        <<"hailo_pci">> -> {<<"Hailo">>, <<"hailo">>, undefined, unknown};
        <<"hailo1x">> -> {<<"Hailo">>, <<"hailo">>, undefined, unknown};
        <<"hailo1x_pci">> -> {<<"Hailo">>, <<"hailo">>, undefined, unknown};
        <<"apex">> -> {<<"Google">>, <<"edge-tpu">>, undefined, unknown};
        <<"edgetpu_platform">> -> {<<"Google">>, <<"edge-tpu">>, undefined, unknown};
        <<"edgetpu-platform">> -> {<<"Google">>, <<"edge-tpu">>, undefined, unknown};
        <<"edgetpu">> -> {<<"Google">>, <<"edge-tpu">>, undefined, unknown};
        <<"armchina">> -> {<<"Arm China">>, <<"zhouyi">>, undefined, unknown};
        <<"intel_vpu">> -> {<<"Intel">>, <<"intel-npu">>, undefined, unknown};
        <<"amdxdna">> -> {<<"AMD">>, <<"amd-xdna">>, undefined, unknown};
        <<"qaic">> -> {<<"Qualcomm">>, <<"qualcomm-ai">>, undefined, unknown};
        <<"ethosu">> -> {<<"Arm">>, <<"ethos-u">>, undefined, unknown};
        <<"habanalabs">> -> {<<"Intel">>, <<"gaudi">>, undefined, unknown};
        <<"axl">> -> {<<"Axelera">>, <<"metis">>, undefined, unknown};
        <<"metis">> -> {<<"Axelera">>, <<"metis">>, undefined, unknown};
        <<"memx_cascade_plus_pcie">> -> {<<"MemryX">>, <<"memryx">>, undefined, unknown};
        <<"memx_pcie_ai_chip">> -> {<<"MemryX">>, <<"memryx">>, undefined, unknown};
        <<"tenstorrent">> -> {<<"Tenstorrent">>, <<"tenstorrent">>, undefined, unknown};
        <<"nvdla">> -> {<<"NVIDIA">>, <<"nvdla">>, undefined, unknown};
        <<"nvhost-nvdla">> -> {<<"NVIDIA">>, <<"nvdla">>, undefined, unknown};
        <<"nvhost_nvdla">> -> {<<"NVIDIA">>, <<"nvdla">>, undefined, unknown};
        _ ->
            classify_by_fw_hints(Raw, DtCompat, AcpiHid, Subsys, RprocName)
    end.

classify_by_fw_hints(Raw, DtCompat, AcpiHid, Subsys, RprocName) ->
    case {Subsys, RprocName} of
        {<<"remoteproc">>, <<"cdsp", _/binary>>} ->
            {<<"Qualcomm">>, <<"hexagon">>, undefined, unknown};
        {<<"edgetpu">>, _} ->
            {<<"Google">>, <<"edge-tpu">>, undefined, unknown};
        _ ->
            case AcpiHid of
                <<"CIXH4000">> ->
                    {<<"Arm China">>, <<"zhouyi">>, undefined, unknown};
                _ ->
                    case silico_npu_ids:is_nvidia_nvdla_compatible(DtCompat) of
                        true ->
                            {<<"NVIDIA">>, <<"nvdla">>, undefined, unknown};
                        false ->
                            case silico_npu_ids:is_google_edgetpu_compatible(DtCompat) orelse
                                 silico_npu_ids:is_google_edgetpu_node_name(maps:get(name, Raw, undefined)) of
                                true ->
                                    {<<"Google">>, <<"edge-tpu">>, undefined, unknown};
                                false ->
                                    case DtCompat of
                                        <<"rockchip,", _/binary>> -> {<<"Rockchip">>, <<"rknpu">>, undefined, unknown};
                                        <<"arm,ethos-u", _/binary>> -> {<<"Arm">>, <<"ethos-u">>, undefined, unknown};
                                        _ -> {undefined, undefined, undefined, unknown}
                                    end
                            end
                    end
            end
    end.

%% ---------------- Bus Sub-struct Normalization ----------------

normalize_pci(M) when is_map(M) ->
    CurSpeed =
        case opt_pos_int(maps:get(current_link_speed_mts, M, undefined)) of
            undefined -> parse_pci_link_speed_mts(maps:get(current_link_speed_raw, M, undefined));
            V -> V
        end,
    MaxSpeed =
        case opt_pos_int(maps:get(max_link_speed_mts, M, undefined)) of
            undefined -> parse_pci_link_speed_mts(maps:get(max_link_speed_raw, M, undefined));
            V2 -> V2
        end,
    Norm = strip_undefined(#{
        slot => opt_nonempty_bin(maps:get(slot, M, undefined)),
        vendor_id => opt_non_neg_int(maps:get(vendor_id, M, undefined)),
        device_id => opt_non_neg_int(maps:get(device_id, M, undefined)),
        subsystem_vendor_id => opt_non_neg_int(maps:get(subsystem_vendor_id, M, undefined)),
        subsystem_device_id => opt_non_neg_int(maps:get(subsystem_device_id, M, undefined)),
        revision => opt_non_neg_int(maps:get(revision, M, undefined)),
        pci_class => opt_non_neg_int(maps:get(pci_class, M, undefined)),
        current_link_speed_mts => CurSpeed,
        current_link_width => opt_pci_link_width(maps:get(current_link_width, M, undefined)),
        max_link_speed_mts => MaxSpeed,
        max_link_width => opt_pci_link_width(maps:get(max_link_width, M, undefined))
    }),
    case map_size(Norm) of
        0 -> undefined;
        _ -> Norm
    end;
normalize_pci(_) ->
    undefined.

normalize_usb(M) when is_map(M) ->
    SpeedBps =
        case opt_pos_int(maps:get(speed_bps, M, undefined)) of
            undefined -> parse_usb_speed_bps(maps:get(speed_mbps_raw, M, undefined));
            V -> V
        end,
    BcdUsb =
        case opt_non_neg_int(maps:get(bcd_usb, M, undefined)) of
            undefined -> parse_usb_version_bcd(maps:get(version_raw, M, undefined));
            V2 -> V2
        end,
    Norm = strip_undefined(#{
        vendor_id => opt_non_neg_int(maps:get(vendor_id, M, undefined)),
        product_id => opt_non_neg_int(maps:get(product_id, M, undefined)),
        bcd_device => opt_non_neg_int(maps:get(bcd_device, M, undefined)),
        bcd_usb => BcdUsb,
        bus_number => opt_pos_int(maps:get(bus_number, M, undefined)),
        device_address => opt_pos_int(maps:get(device_address, M, undefined)),
        location_id => opt_non_neg_int(maps:get(location_id, M, undefined)),
        speed_bps => SpeedBps,
        port_path => opt_nonempty_bin(maps:get(port_path, M, undefined))
    }),
    case map_size(Norm) of
        0 -> undefined;
        _ -> Norm
    end;
normalize_usb(_) ->
    undefined.

%% Parse Linux PCI link speed strings like "2.5 GT/s PCIe", "5.0 GT/s PCIe",
%% "8.0 GT/s PCIe", "16.0 GT/s PCIe", "32.0 GT/s PCIe", "64.0 GT/s PCIe" into integer MT/s.
-spec parse_pci_link_speed_mts(term()) -> pos_integer() | undefined.
parse_pci_link_speed_mts(Bin) when is_binary(Bin) ->
    Str = string:trim(binary_to_list(Bin)),
    case string:tokens(Str, " \t") of
        [NumStr, Unit | _] ->
            LowerUnit = string:lowercase(Unit),
            case {parse_decimal_scaled(NumStr, 1000), LowerUnit} of
                {{ok, Mts}, "gt/s"} when Mts > 0 -> Mts;
                {{ok, Mts}, "mt/s"} when Mts > 0 -> Mts div 1000;
                _ -> undefined
            end;
        _ ->
            undefined
    end;
parse_pci_link_speed_mts(_) ->
    undefined.

%% Parse Linux sysfs USB speed strings in Mbps ("1.5", "12", "480", "5000", "10000", "20000")
%% into exact integer bits per second.
-spec parse_usb_speed_bps(term()) -> pos_integer() | undefined.
parse_usb_speed_bps(N) when is_integer(N), N > 0 ->
    N;
parse_usb_speed_bps(Bin) when is_binary(Bin) ->
    Str = string:trim(binary_to_list(Bin)),
    case parse_decimal_scaled(Str, 1000000) of
        {ok, Bps} when Bps > 0 -> Bps;
        _ -> undefined
    end;
parse_usb_speed_bps(_) ->
    undefined.

%% Parse Linux sysfs USB version string like " 2.10" or "3.20" into BCD integer (0x0210 / 0x0320).
-spec parse_usb_version_bcd(term()) -> non_neg_integer() | undefined.
parse_usb_version_bcd(Bin) when is_binary(Bin) ->
    Str = string:trim(binary_to_list(Bin)),
    case string:split(Str, ".") of
        [MajStr, MinStr] ->
            try {list_to_integer(MajStr), list_to_integer(pad2(MinStr))} of
                {Maj, Min} when Maj >= 0, Maj =< 9, Min >= 0, Min =< 99 ->
                    (Maj bsl 8) bor ((Min div 10) bsl 4) bor (Min rem 10);
                _ ->
                    undefined
            catch
                _:_ -> undefined
            end;
        _ ->
            undefined
    end;
parse_usb_version_bcd(_) ->
    undefined.

pad2([C]) -> [C, $0];
pad2([C1, C2 | _]) -> [C1, C2];
pad2(_) -> "00".

parse_decimal_scaled(Str, Scale) ->
    case string:split(Str, ".") of
        [IntPart] ->
            try list_to_integer(IntPart) of
                I when I >= 0 -> {ok, I * Scale};
                _ -> error
            catch
                _:_ -> error
            end;
        [IntPart, FracPart] ->
            try {list_to_integer(IntPart), list_to_integer(FracPart)} of
                {I, F} when I >= 0, F >= 0, length(FracPart) >= 1, length(FracPart) =< 6 ->
                    Denom = pow10(length(FracPart)),
                    {ok, I * Scale + (F * Scale) div Denom};
                _ ->
                    error
            catch
                _:_ -> error
            end;
        _ ->
            error
    end.

pow10(0) -> 1;
pow10(N) -> 10 * pow10(N - 1).

%% ---------------- Details Sanitization (Closed Value Type) ----------------

sanitize_details(Map) when is_map(Map) ->
    maps:fold(
        fun(K, V, Acc) ->
            case is_binary(K) andalso byte_size(K) > 0 of
                true ->
                    case sanitize_detail_value(V) of
                        {ok, Clean} -> Acc#{K => Clean};
                        error -> Acc
                    end;
                false ->
                    Acc
            end
        end,
        #{},
        Map
    );
sanitize_details(_) ->
    #{}.

sanitize_detail_value(V) when is_binary(V), byte_size(V) > 0 -> {ok, V};
sanitize_detail_value(V) when is_integer(V) -> {ok, V};
sanitize_detail_value(V) when is_boolean(V) -> {ok, V};
sanitize_detail_value(List) when is_list(List), List =/= [] ->
    case lists:all(fun(E) -> is_binary(E) andalso byte_size(E) > 0 end, List) of
        true ->
            {ok, lists:sort(List)};
        false ->
            case lists:all(fun is_integer/1, List) of
                true -> {ok, lists:sort(List)};
                false -> error
            end
    end;
sanitize_detail_value(_) ->
    error.

%% ---------------- Open Namespaced Capabilities Projection ----------------

-spec capabilities(map()) -> map().
capabilities(#{probe := Probe, devices := Devices}) ->
    ReadyCount = length([D || D <- Devices, maps:get(state, D, unknown) =:= ready]),
    AccessibleCount = length([D || D <- Devices, maps:get(accessible, D, false) =:= true]),
    Families = lists:usort(lists:filtermap(
        fun(D) ->
            case maps:get(family, D, undefined) of
                undefined -> false;
                F -> {true, F}
            end
        end,
        Devices
    )),
    Buses = lists:usort([atom_to_binary(maps:get(bus, D, unknown), utf8) || D <- Devices]),
    Drivers = lists:usort(lists:filtermap(
        fun(D) ->
            case maps:get(driver, D, undefined) of
                undefined -> false;
                Drv -> {true, Drv}
            end
        end,
        Devices
    )),
    #{
        <<"npu.count">> => length(Devices),
        <<"npu.ready_count">> => ReadyCount,
        <<"npu.accessible_count">> => AccessibleCount,
        <<"npu.families">> => Families,
        <<"npu.buses">> => Buses,
        <<"npu.drivers">> => Drivers,
        <<"npu.probe_complete">> => maps:get(complete, Probe, true) =:= true
    }.

%% ---------------- Formatted Human Summary ----------------

-spec format_devices(map()) -> binary().
format_devices(#{probe := Probe, host := Host, devices := Devices}) ->
    Header = io_lib:format(
        "Silico.NPU (~s/~s, method=~s, devices=~B)~n",
        [
            maps:get(os, Host, unknown),
            maps:get(arch, Host, unknown),
            maps:get(method, Probe, pure_erlang),
            length(Devices)
        ]
    ),
    Body =
        case Devices of
            [] ->
                ["  (no NPU devices detected)\n"];
            _ ->
                [
                    format_device_line(Idx, Dev)
                    || {Idx, Dev} <- lists:zip(lists:seq(0, length(Devices) - 1), Devices)
                ]
        end,
    iolist_to_binary([Header | Body]).

format_device_line(Idx, Dev) ->
    Name = maps:get(name, Dev, <<"unknown">>),
    Ident = format_identity(Dev),
    Bus = atom_to_list(maps:get(bus, Dev, unknown)),
    State = atom_to_list(maps:get(state, Dev, unknown)),
    Parts = lists:filter(
        fun(S) -> S =/= "" end,
        [
            "bus=" ++ Bus,
            "state=" ++ State,
            format_opt_cores(maps:get(cores, Dev, undefined)),
            format_opt_freq(
                maps:get(min_freq_khz, Dev, undefined),
                maps:get(max_freq_khz, Dev, undefined),
                maps:get(cur_freq_khz, Dev, undefined)
            ),
            format_opt_dev_path(
                maps:get(device_path, Dev, undefined),
                maps:get(accessible, Dev, undefined)
            ),
            format_opt_pci(maps:get(pci, Dev, undefined)),
            format_opt_usb(maps:get(usb, Dev, undefined)),
            format_opt_driver(
                maps:get(driver, Dev, undefined),
                maps:get(driver_version, Dev, undefined)
            )
        ]
    ),
    io_lib:format("  [~B] ~s  ~s  ~s~n", [Idx, Name, Ident, string:join(Parts, "  ")]).

format_identity(Dev) ->
    Vendor = maps:get(vendor, Dev, undefined),
    Family = maps:get(family, Dev, undefined),
    Arch = maps:get(architecture, Dev, undefined),
    Model = maps:get(model, Dev, undefined),
    Base =
        case {Vendor, Family} of
            {undefined, undefined} -> "unknown";
            {V, undefined} -> binary_to_list(V);
            {undefined, F} -> binary_to_list(F);
            {V, F} -> binary_to_list(V) ++ " / " ++ binary_to_list(F)
        end,
    Extra = lists:filter(
        fun(S) -> S =/= "" end,
        [
            case Arch of undefined -> ""; A -> "arch=" ++ binary_to_list(A) end,
            case Model of undefined -> ""; M -> binary_to_list(M) end
        ]
    ),
    case Extra of
        [] -> Base;
        _ -> Base ++ " (" ++ string:join(Extra, ", ") ++ ")"
    end.

format_opt_cores(N) when is_integer(N), N > 0 ->
    "cores=" ++ integer_to_list(N);
format_opt_cores(_) ->
    "".

format_opt_freq(MinK, MaxK, CurK) ->
    case {MinK, MaxK, CurK} of
        {Min, Max, _} when is_integer(Min), is_integer(Max), Min > 0, Max >= Min ->
            io_lib:format("freq=~B-~BMHz", [round(Min / 1000), round(Max / 1000)]);
        {_, Max, _} when is_integer(Max), Max > 0 ->
            io_lib:format("max=~BMHz", [round(Max / 1000)]);
        {_, _, Cur} when is_integer(Cur), Cur > 0 ->
            io_lib:format("cur=~BMHz", [round(Cur / 1000)]);
        _ ->
            ""
    end.

format_opt_dev_path(undefined, _) ->
    "";
format_opt_dev_path(Path, true) ->
    "dev=" ++ binary_to_list(Path) ++ " (rw)";
format_opt_dev_path(Path, false) ->
    "dev=" ++ binary_to_list(Path) ++ " (no-rw)";
format_opt_dev_path(Path, _) ->
    "dev=" ++ binary_to_list(Path).

format_opt_pci(#{vendor_id := V, device_id := D} = Pci) ->
    IdStr = lists:flatten(io_lib:format("~4.16.0b:~4.16.0b", [V, D])),
    Link =
        case {maps:get(current_link_speed_mts, Pci, undefined), maps:get(current_link_width, Pci, undefined)} of
            {S, W} when is_integer(S), is_integer(W) ->
                lists:flatten(io_lib:format("@~.1fGT/s x~B", [S / 1000.0, W]));
            _ ->
                ""
        end,
    "pci=" ++ IdStr ++ Link;
format_opt_pci(_) ->
    "".

format_opt_usb(#{vendor_id := V, product_id := P} = Usb) ->
    IdStr = lists:flatten(io_lib:format("~4.16.0b:~4.16.0b", [V, P])),
    Spd =
        case maps:get(speed_bps, Usb, undefined) of
            Bps when is_integer(Bps), Bps >= 1000000000 ->
                lists:flatten(io_lib:format("@~BGbps", [Bps div 1000000000]));
            Bps when is_integer(Bps), Bps >= 1000000 ->
                lists:flatten(io_lib:format("@~BMbps", [Bps div 1000000]));
            _ ->
                ""
        end,
    "usb=" ++ IdStr ++ Spd;
format_opt_usb(_) ->
    "".

format_opt_driver(undefined, _) ->
    "";
format_opt_driver(Drv, undefined) ->
    "driver=" ++ binary_to_list(Drv);
format_opt_driver(Drv, Ver) ->
    "driver=" ++ binary_to_list(Drv) ++ " " ++ binary_to_list(Ver).

%% ---------------- Host Detection & Generic Helpers ----------------

-spec detect_host() -> #{os := atom(), arch := atom()}.
detect_host() ->
    SysArch =
        try erlang:system_info(system_architecture) of
            S -> S
        catch
            _:_ -> "unknown"
        end,
    {Arch, IsWasm} = detect_arch(SysArch),
    Os = detect_os(IsWasm),
    #{os => Os, arch => Arch}.

-spec detect_arch(string()) -> {atom(), boolean()}.
detect_arch(SysArch) ->
    Lower = string:lowercase(SysArch),
    case {has_sub(Lower, "wasm64"), has_sub(Lower, "wasm32") orelse has_sub(Lower, "wasm")} of
        {true, _} -> {wasm64, true};
        {_, true} -> {wasm32, true};
        _ -> {match_native_arch(Lower), false}
    end.

has_sub(Str, Sub) ->
    string:find(Str, Sub) =/= nomatch.

match_native_arch(Lower) ->
    Rules = [
        {"aarch64", aarch64},
        {"arm64", aarch64},
        {"x86_64", x86_64},
        {"amd64", x86_64},
        {"riscv64", riscv64},
        {"riscv32", riscv32},
        {"arm", arm},
        {"i686", x86},
        {"i386", x86}
    ],
    find_arch_rule(Lower, Rules).

find_arch_rule(_Lower, []) -> unknown;
find_arch_rule(Lower, [{Sub, Arch} | Rest]) ->
    case has_sub(Lower, Sub) of
        true -> Arch;
        false -> find_arch_rule(Lower, Rest)
    end.

detect_os(true) -> wasm;
detect_os(false) ->
    case os:type() of
        {unix, darwin} -> macos;
        {unix, linux} -> linux;
        {unix, freebsd} -> freebsd;
        {win32, _} -> windows;
        _ -> unknown
    end.

opt_nonempty_bin(B) when is_binary(B), byte_size(B) > 0 -> B;
opt_nonempty_bin(_) -> undefined.

opt_pos_int(N) when is_integer(N), N > 0 -> N;
opt_pos_int(_) -> undefined.

opt_pci_link_width(W) when is_integer(W), W >= 1, W =< 32 -> W;
opt_pci_link_width(_) -> undefined.

opt_non_neg_int(N) when is_integer(N), N >= 0 -> N;
opt_non_neg_int(_) -> undefined.

first_defined([]) -> undefined;
first_defined([undefined | Rest]) -> first_defined(Rest);
first_defined([Val | _]) -> Val.

strip_undefined(Map) when is_map(Map) ->
    maps:fold(
        fun(_K, undefined, Acc) -> Acc;
           (K, V, Acc) when is_map(V) -> Acc#{K => strip_undefined(V)};
           (K, V, Acc) when is_list(V) -> Acc#{K => [strip_undefined_elem(E) || E <- V]};
           (K, V, Acc) -> Acc#{K => V}
        end,
        #{},
        Map
    ).

strip_undefined_elem(E) when is_map(E) -> strip_undefined(E);
strip_undefined_elem(E) -> E.
