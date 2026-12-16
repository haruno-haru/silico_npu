-module(silico_npu_linux_pure).

-include_lib("kernel/include/file.hrl").

-export([probe_raw/0, resolve_realpath/1, resolve_sysfs_realpath/1, is_qcom_cdsp_name/1]).

-spec probe_raw() -> {ok, map()} | {error, term()}.
probe_raw() ->
    case os:type() of
        {unix, linux} ->
            case filelib:is_dir("/sys") of
                false ->
                    {error, sysfs_unavailable};
                true ->
                    Host = silico_npu_normalize:detect_host(),
                    KernelRel = read_trimmed("/proc/sys/kernel/osrelease"),
                    {Devs1, W1, C1} = probe_accel(),
                    {Devs2, W2, C2} = probe_hailo(),
                    {Devs2b, W2b, C2b} = probe_chardev_class("hailo1x", none, false, true),
                    {Devs3, W3, C3} = probe_chardev_class("apex", none, false, false),
                    {Devs3b, W3b, C3b} = probe_chardev_class("tenstorrent", none, true, false),
                    {Devs3c, W3c, C3c} = probe_chardev_class("metis", none, false, false),
                    {Devs3d, W3d, C3d} = probe_chardev_class("memx_pcie", none, false, false),
                    {Devs3e, W3e, C3e} = probe_chardev_class("habanalabs", "hl_controlD", false, false),
                    {Devs3f, W3f, C3f} = probe_rknpu_bsp(),
                    {Devs4, W4, C4} = probe_armchina_aipu(),
                    {Devs5, W5, C5} = probe_remoteproc_cdsp(),
                    {Devs6, W6, C6} = probe_pci_allowlist(),
                    {Devs7, W7, C7} = probe_usb_allowlist(),
                    Complete = lists:all(
                        fun(X) -> X end,
                        [C1, C2, C2b, C3, C3b, C3c, C3d, C3e, C3f, C4, C5, C6, C7]
                    ),
                    Base = #{
                        os => maps:get(os, Host),
                        arch => maps:get(arch, Host),
                        complete => Complete,
                        warnings => lists:append([W1, W2, W2b, W3, W3b, W3c, W3d, W3e, W3f, W4, W5, W6, W7]),
                        raw_devices => lists:append([Devs1, Devs2, Devs2b, Devs3, Devs3b, Devs3c, Devs3d, Devs3e, Devs3f, Devs4, Devs5, Devs6, Devs7])
                    },
                    {ok, maybe_put(Base, kernel_release, KernelRel)}
            end;
        _ ->
            {error, unsupported_os}
    end.

%% ---------------- Phase 1: Bound NPU Devices ----------------

probe_accel() ->
    list_dir_fold("/sys/class/accel", <<"accel">>, fun(Name, {DAcc, WAcc}) ->
        case lists:prefix("accel_controlD", Name) of
            true ->
                {DAcc, WAcc};
            false ->
                CDir = "/sys/class/accel/" ++ Name,
                case resolve_class_phys_dir(CDir) of
                    error ->
                        {DAcc, [<<"vanished_sysfs_device:accel">> | WAcc]};
                    {ok, PhysDir} ->
                        DevNode = resolve_accel_dev_node(Name),
                        {DevAccess, WNew} = check_dev_node(DevNode),
                        {Bus, PciMap, Numa} = maybe_pci_attrs(PhysDir),
                        {Drv, DrvVer} = read_driver_and_version(PhysDir),
                        Groups0 = read_iommu_groups(PhysDir),
                        FreqMap =
                            case read_devfreq(PhysDir) of
                                M when map_size(M) > 0 -> M;
                                _ -> read_ivpu_freq(PhysDir)
                            end,
                        Details0 = add_dev_major_minor(CDir, #{<<"linux.subsystem">> => <<"accel">>}),
                        Details1 = maybe_put_bin(Details0, <<"linux.modalias">>, read_trimmed(PhysDir ++ "/modalias")),
                        Details2 = maybe_put_bin(Details1, <<"dt.compatible">>, read_dt_compatible(PhysDir)),
                        {DrvF, DrvVerF, CoresOpt, GroupsF, Claimed, DetailsF} =
                            case {Drv, maps:get(<<"linux.modalias">>, Details2, undefined)} of
                                {undefined, <<"platform:rknn">>} ->
                                    enrich_rocket_rknn(Groups0, Details2);
                                _ ->
                                    {Drv, DrvVer, undefined, Groups0, [], Details2}
                            end,
                        Dev0 = maps:merge(FreqMap, #{
                            id => list_to_binary(PhysDir),
                            name => list_to_binary(Name),
                            bus => Bus,
                            phase => 1,
                            state => ready,
                            iommu_groups => GroupsF,
                            claimed_paths => Claimed,
                            details => DetailsF
                        }),
                        Dev1 = maps:merge(Dev0, DevAccess),
                        Dev2 = maybe_put(Dev1, driver, DrvF),
                        Dev3 = maybe_put(Dev2, driver_version, DrvVerF),
                        Dev4 = maybe_put(Dev3, cores, CoresOpt),
                        Dev5 = maybe_put(Dev4, pci, PciMap),
                        Dev6 = maybe_put(Dev5, numa_node, Numa),
                        {[Dev6 | DAcc], WNew ++ WAcc}
                end
        end
    end).

enrich_rocket_rknn(Groups0, Details0) ->
    Dir = "/sys/bus/platform/drivers/rocket",
    case list_dir_entries(Dir) of
        [] ->
            {undefined, undefined, undefined, Groups0, [], Details0};
        Entries ->
            CoreEntries = [
                E || E <- Entries,
                     E =/= "module",
                     is_sysfs_device_symlink(Dir ++ "/" ++ E)
            ],
            {CoreNames, Claimed, Groups, CompatOpt} = lists:foldl(
                fun(E, {NAcc, CAcc, GAcc, Comp0}) ->
                    case resolve_sysfs_realpath(Dir ++ "/" ++ E) of
                        {ok, Res} ->
                            G1 = read_iommu_groups(Res) ++ GAcc,
                            Comp1 =
                                case Comp0 of
                                    undefined -> read_dt_compatible(Res);
                                    _ -> Comp0
                                end,
                            {[list_to_binary(E) | NAcc], [list_to_binary(Res) | CAcc], G1, Comp1};
                        error ->
                            {NAcc, CAcc, GAcc, Comp0}
                    end
                end,
                {[], [], Groups0, undefined},
                CoreEntries
            ),
            case length(CoreNames) of
                0 ->
                    {undefined, undefined, undefined, Groups0, [], Details0};
                Cnt ->
                    DrvVer = read_trimmed(Dir ++ "/module/version"),
                    Details1 = Details0#{<<"linux.core_nodes">> => CoreNames},
                    Details2 =
                        case maps:is_key(<<"dt.compatible">>, Details1) of
                            true -> Details1;
                            false -> maybe_put_bin(Details1, <<"dt.compatible">>, CompatOpt)
                        end,
                    {<<"rocket">>, DrvVer, Cnt, Groups, Claimed, Details2}
            end
    end.

probe_hailo() ->
    list_dir_fold("/sys/class/hailo_chardev", <<"hailo_chardev">>, fun(Name, {DAcc, WAcc}) ->
        CDir = "/sys/class/hailo_chardev/" ++ Name,
        case resolve_class_phys_dir(CDir) of
            error ->
                {DAcc, [<<"vanished_sysfs_device:hailo_chardev">> | WAcc]};
            {ok, PhysDir} ->
                {DevAccess, WNew} = check_dev_node("/dev/" ++ Name),
                {Bus, PciMap, Numa} = maybe_pci_attrs(PhysDir),
                {Drv, DrvVer} = read_driver_and_version(PhysDir),
                Details0 = add_dev_major_minor(CDir, #{<<"linux.subsystem">> => <<"hailo_chardev">>}),
                Details1 = maybe_put_bin(Details0, <<"hailo.accelerator_type">>, read_trimmed(CDir ++ "/accelerator_type")),
                Details2 = maybe_put_bin(Details1, <<"hailo.board_location">>, read_trimmed(CDir ++ "/board_location")),
                Details3 = maybe_put_bin(Details2, <<"hailo.device_id">>, read_trimmed(CDir ++ "/device_id")),
                Dev0 = #{
                    id => list_to_binary(PhysDir),
                    name => list_to_binary(Name),
                    bus => Bus,
                    phase => 1,
                    state => ready,
                    iommu_groups => read_iommu_groups(PhysDir),
                    details => Details3
                },
                Dev1 = maps:merge(Dev0, DevAccess),
                Dev2 = maybe_put(Dev1, driver, Drv),
                Dev3 = maybe_put(Dev2, driver_version, DrvVer),
                Dev4 = maybe_put(Dev3, pci, PciMap),
                Dev5 = maybe_put(Dev4, numa_node, Numa),
                {[Dev5 | DAcc], WNew ++ WAcc}
        end
    end).

probe_chardev_class(ClassName, SkipPrefix, BangToSlash, ReadHailoDevId) ->
    ClassBin = list_to_binary(ClassName),
    ClassRoot = "/sys/class/" ++ ClassName,
    list_dir_fold(ClassRoot, ClassBin, fun(Name, {DAcc, WAcc}) ->
        Skip = (SkipPrefix =/= none) andalso lists:prefix(SkipPrefix, Name),
        case Skip of
            true ->
                {DAcc, WAcc};
            false ->
                CDir = ClassRoot ++ "/" ++ Name,
                case resolve_class_phys_dir(CDir) of
                    error ->
                        {DAcc, WAcc};
                    {ok, PhysDir} ->
                        DevRel =
                            case BangToSlash of
                                true -> [case C of $! -> $/; _ -> C end || C <- Name];
                                false -> Name
                            end,
                        {DevAccess, WNew} = check_dev_node("/dev/" ++ DevRel),
                        {Bus, PciMap, Numa} = maybe_pci_attrs(PhysDir),
                        {Drv, DrvVer} = read_driver_and_version(PhysDir),
                        Details0 = add_dev_major_minor(CDir, #{<<"linux.subsystem">> => ClassBin}),
                        Details1 =
                            case ReadHailoDevId of
                                true -> maybe_put_bin(Details0, <<"hailo.device_id">>, read_trimmed(CDir ++ "/device_id"));
                                false -> Details0
                            end,
                        Dev0 = #{
                            id => list_to_binary(PhysDir),
                            name => list_to_binary(Name),
                            bus => Bus,
                            phase => 1,
                            state => ready,
                            iommu_groups => read_iommu_groups(PhysDir),
                            details => Details1
                        },
                        Dev1 = maps:merge(Dev0, DevAccess),
                        Dev2 = maybe_put(Dev1, driver, Drv),
                        Dev3 = maybe_put(Dev2, driver_version, DrvVer),
                        Dev4 = maybe_put(Dev3, pci, PciMap),
                        Dev5 = maybe_put(Dev4, numa_node, Numa),
                        {[Dev5 | DAcc], WNew ++ WAcc}
                end
        end
    end).

find_drm_render_node_for_phys(PhysDir) ->
    Matches = lists:filter(
        fun(Entry) ->
            lists:prefix("renderD", Entry) andalso
                resolve_sysfs_realpath("/sys/class/drm/" ++ Entry ++ "/device") =:= {ok, PhysDir}
        end,
        list_dir_entries("/sys/class/drm")
    ),
    case lists:sort(Matches) of
        [First | _] -> {ok, First};
        [] -> error
    end.

probe_rknpu_bsp() ->
    Dir = "/sys/bus/platform/drivers/RKNPU",
    list_dir_fold(Dir, <<"RKNPU">>, fun(Entry, {DAcc, WAcc}) ->
        EntryPath = Dir ++ "/" ++ Entry,
        case Entry =:= "module" orelse not is_sysfs_device_symlink(EntryPath) of
            true ->
                {DAcc, WAcc};
            false ->
                case resolve_sysfs_realpath(EntryPath) of
                    error ->
                        {DAcc, WAcc};
                    {ok, PhysDir} ->
                        {NameBin, SubsysBin, DevAccess, WNew, Details0} =
                            case find_drm_render_node_for_phys(PhysDir) of
                                {ok, RenderName} ->
                                    {DA, WN} = check_dev_node("/dev/dri/" ++ RenderName),
                                    D0 = add_dev_major_minor("/sys/class/drm/" ++ RenderName, #{<<"linux.subsystem">> => <<"drm">>}),
                                    {list_to_binary(RenderName), <<"drm">>, DA, WN, D0};
                                error ->
                                    case file:read_link_info("/dev/rknpu", [raw]) of
                                        {ok, _} ->
                                            {DA, WN} = check_dev_node("/dev/rknpu"),
                                            D0 = add_dev_major_minor("/sys/class/misc/rknpu", #{<<"linux.subsystem">> => <<"misc">>}),
                                            {<<"rknpu">>, <<"misc">>, DA, WN, D0};
                                        {error, _} ->
                                            {DA, WN} = check_dev_node("/dev/rknpu"),
                                            {list_to_binary(Entry), <<"platform">>, DA, WN, #{<<"linux.subsystem">> => <<"platform">>}}
                                    end
                            end,
                        _ = SubsysBin,
                        {Drv, DrvVer} = read_driver_and_version(PhysDir),
                        DfMap = read_devfreq(PhysDir),
                        Details1 = maybe_put_bin(Details0, <<"linux.modalias">>, read_trimmed(PhysDir ++ "/modalias")),
                        Details2 = maybe_put_bin(Details1, <<"dt.compatible">>, read_dt_compatible(PhysDir)),
                        Dev0 = maps:merge(DfMap, #{
                            id => list_to_binary(PhysDir),
                            name => NameBin,
                            bus => soc,
                            phase => 1,
                            state => ready,
                            iommu_groups => read_iommu_groups(PhysDir),
                            details => Details2
                        }),
                        Dev1 = maps:merge(Dev0, DevAccess),
                        Dev2 = maybe_put(Dev1, driver, Drv),
                        Dev3 = maybe_put(Dev2, driver_version, DrvVer),
                        Dev4 = maybe_put(Dev3, numa_node, read_numa_node(PhysDir)),
                        {[Dev4 | DAcc], WNew ++ WAcc}
                end
        end
    end).

probe_armchina_aipu() ->
    Dir = "/sys/bus/platform/drivers/armchina",
    list_dir_fold(Dir, <<"armchina">>, fun(Entry, {DAcc, WAcc}) ->
        EntryPath = Dir ++ "/" ++ Entry,
        case Entry =:= "module" orelse not is_sysfs_device_symlink(EntryPath) of
            true ->
                {DAcc, WAcc};
            false ->
                case resolve_sysfs_realpath(EntryPath) of
                    error ->
                        {DAcc, WAcc};
                    {ok, PhysDir} ->
                        {DevAccess, WNew} = check_dev_node("/dev/aipu"),
                        {Drv, DrvVer} = read_driver_and_version(PhysDir),
                        DfMap = read_devfreq(PhysDir),
                        Details0 = add_dev_major_minor("/sys/class/misc/aipu", #{<<"linux.subsystem">> => <<"misc">>}),
                        Details1 = maybe_put_bin(Details0, <<"acpi.hid">>, read_trimmed(PhysDir ++ "/firmware_node/hid")),
                        Details2 = maybe_put_bin(Details1, <<"linux.modalias">>, read_trimmed(PhysDir ++ "/modalias")),
                        Details3 = maybe_put_bin(Details2, <<"dt.compatible">>, read_dt_compatible(PhysDir)),
                        CoreEntries = [E || E <- list_dir_entries(PhysDir), lists:prefix("CIXH4010:", E)],
                        Claimed = lists:filtermap(
                            fun(E) ->
                                case resolve_sysfs_realpath(PhysDir ++ "/" ++ E) of
                                    {ok, R} -> {true, list_to_binary(R)};
                                    error -> false
                                end
                            end,
                            CoreEntries
                        ),
                        {CoresOpt, DetailsF} =
                            case CoreEntries of
                                [] -> {undefined, Details3};
                                _ -> {length(CoreEntries), Details3#{<<"linux.core_nodes">> => [list_to_binary(E) || E <- CoreEntries]}}
                            end,
                        Dev0 = maps:merge(DfMap, #{
                            id => list_to_binary(PhysDir),
                            name => <<"aipu">>,
                            bus => soc,
                            phase => 1,
                            state => ready,
                            iommu_groups => read_iommu_groups(PhysDir),
                            claimed_paths => Claimed,
                            details => DetailsF
                        }),
                        Dev1 = maps:merge(Dev0, DevAccess),
                        Dev2 = maybe_put(Dev1, driver, Drv),
                        Dev3 = maybe_put(Dev2, driver_version, DrvVer),
                        Dev4 = maybe_put(Dev3, cores, CoresOpt),
                        Dev5 = maybe_put(Dev4, numa_node, read_numa_node(PhysDir)),
                        {[Dev5 | DAcc], WNew ++ WAcc}
                end
        end
    end).

probe_remoteproc_cdsp() ->
    list_dir_fold("/sys/class/remoteproc", <<"remoteproc">>, fun(Entry, {DAcc, WAcc}) ->
        RDir = "/sys/class/remoteproc/" ++ Entry,
        case read_trimmed(RDir ++ "/name") of
            undefined ->
                {DAcc, WAcc};
            RNameBin ->
                RName = binary_to_list(RNameBin),
                case is_qcom_cdsp_name(RName) of
                    false ->
                        {DAcc, WAcc};
                    true ->
                        case resolve_class_phys_dir(RDir) of
                            error ->
                                {DAcc, WAcc};
                            {ok, PhysDir} ->
                                RStateBin = read_trimmed(RDir ++ "/state"),
                                State =
                                    case RStateBin of
                                        <<"running">> -> ready;
                                        <<"attached">> -> ready;
                                        <<"offline">> -> offline;
                                        <<"detached">> -> offline;
                                        <<"crashed">> -> crashed;
                                        _ -> unknown
                                    end,
                                {Drv, DrvVer} = read_driver_and_version(PhysDir),
                                PrimaryPath = "/dev/fastrpc-" ++ RName,
                                SecPath = "/dev/fastrpc-" ++ RName ++ "-secure",
                                HasPrimary = element(1, file:read_link_info(PrimaryPath, [raw])) =:= ok,
                                HasSec = element(1, file:read_link_info(SecPath, [raw])) =:= ok,
                                {DevAccess, WNew} =
                                    case {HasPrimary, HasSec} of
                                        {true, _} -> check_dev_node(PrimaryPath);
                                        {false, true} -> check_dev_node(SecPath);
                                        {false, false} -> check_dev_node(PrimaryPath)
                                    end,
                                Details0 = #{
                                    <<"linux.subsystem">> => <<"remoteproc">>,
                                    <<"remoteproc.name">> => RNameBin
                                },
                                Details1 = maybe_put_bin(Details0, <<"remoteproc.state">>, RStateBin),
                                Details2 = maybe_put_bin(Details1, <<"remoteproc.firmware">>, read_trimmed(RDir ++ "/firmware")),
                                Details3 = maybe_put_bin(Details2, <<"dt.compatible">>, read_dt_compatible(PhysDir)),
                                Details4 =
                                    case HasSec of
                                        true -> Details3#{<<"fastrpc.secure_device_path">> => list_to_binary(SecPath)};
                                        false -> Details3
                                    end,
                                Dev0 = #{
                                    id => list_to_binary(PhysDir),
                                    name => RNameBin,
                                    bus => soc,
                                    phase => 1,
                                    state => State,
                                    iommu_groups => read_iommu_groups(PhysDir),
                                    details => Details4
                                },
                                Dev1 = maps:merge(Dev0, DevAccess),
                                Dev2 = maybe_put(Dev1, driver, Drv),
                                Dev3 = maybe_put(Dev2, driver_version, DrvVer),
                                Dev4 = maybe_put(Dev3, numa_node, read_numa_node(PhysDir)),
                                {[Dev4 | DAcc], WNew ++ WAcc}
                        end
                end
        end
    end).

%% ---------------- Phase 2: Explicit-Allowlist PCI & USB ----------------

probe_pci_allowlist() ->
    list_dir_fold("/sys/bus/pci/devices", <<"pci">>, fun(Slot, {DAcc, WAcc}) ->
        PDir = "/sys/bus/pci/devices/" ++ Slot,
        case {read_hex_u16(PDir ++ "/vendor"), read_hex_u16(PDir ++ "/device")} of
            {Vid, Did} when is_integer(Vid), is_integer(Did) ->
                Sdid = read_hex_u16(PDir ++ "/subsystem_device"),
                PClass = read_hex_u32(PDir ++ "/class"),
                IsBridge = is_integer(PClass) andalso ((PClass bsr 16) band 16#ff) =:= 16#06,
                case (not IsBridge) andalso is_known_npu_pci(Vid, Did, Sdid) of
                    false ->
                        {DAcc, WAcc};
                    true ->
                        case resolve_sysfs_realpath(PDir) of
                            error ->
                                {DAcc, WAcc};
                            {ok, PhysDir} ->
                                {PciMap, Numa} = read_pci_info(PhysDir),
                                {Drv, DrvVer} = read_driver_and_version(PhysDir),
                                Groups = read_iommu_groups(PhysDir),
                                {VfioFields, VfioDetails, WNew} =
                                    maybe_cloud_tpu_vfio(Vid, Did, Drv, Groups, PhysDir),
                                Dev0 = maps:merge(#{
                                    id => list_to_binary(PhysDir),
                                    name => list_to_binary(Slot),
                                    bus => pci,
                                    phase => 2,
                                    state => unknown,
                                    pci => PciMap,
                                    iommu_groups => Groups,
                                    details => maps:merge(#{<<"linux.subsystem">> => <<"pci">>}, VfioDetails)
                                }, VfioFields),
                                Dev1 = maybe_put(Dev0, driver, Drv),
                                Dev2 = maybe_put(Dev1, driver_version, DrvVer),
                                Dev3 = maybe_put(Dev2, numa_node, Numa),
                                {[Dev3 | DAcc], WNew ++ WAcc}
                        end
                end;
            _ ->
                {DAcc, WAcc}
        end
    end).

maybe_cloud_tpu_vfio(16#1ae0, Did, <<"vfio-pci">>, Groups, PhysDir)
  when Did =:= 16#0062; Did =:= 16#0063; Did =:= 16#006f; Did =:= 16#0076 ->
    BestVdev =
        case lists:sort([E || E <- list_dir_entries(PhysDir ++ "/vfio-dev"), hd(E) =/= $.]) of
            [First | _] -> First;
            [] -> undefined
        end,
    VDetails =
        case BestVdev of
            undefined -> #{};
            V -> #{<<"linux.vfio_device">> => list_to_binary(V)}
        end,
    LegacyNode =
        case Groups of
            [Gid | _] ->
                Std = "/dev/vfio/" ++ integer_to_list(Gid),
                NoIommu = "/dev/vfio/noiommu-" ++ integer_to_list(Gid),
                case file:read_link_info(Std, [raw]) of
                    {ok, _} -> {found, Std};
                    {error, _} ->
                        case file:read_link_info(NoIommu, [raw]) of
                            {ok, _} -> {found, NoIommu};
                            {error, _} -> {missing, Std}
                        end
                end;
            [] ->
                none
        end,
    CdevNode =
        case BestVdev of
            undefined ->
                none;
            V2 ->
                CP = "/dev/vfio/devices/" ++ V2,
                case file:read_link_info(CP, [raw]) of
                    {ok, _} -> {found, CP, lists:prefix("noiommu-", V2)};
                    {error, _} -> {missing, CP}
                end
        end,
    {Fields, Warnings} =
        case {LegacyNode, CdevNode} of
            {{found, VfioNode}, _} ->
                GrpRw = is_dev_rw(VfioNode),
                {CtlRw, CtlWarn} =
                    case file:read_link_info("/dev/vfio/vfio", [raw]) of
                        {ok, _} -> {is_dev_rw("/dev/vfio/vfio"), []};
                        {error, _} -> {false, [<<"missing_device_node:/dev/vfio/vfio">>]}
                    end,
                {#{
                    device_path => list_to_binary(VfioNode),
                    accessible => GrpRw andalso CtlRw,
                    state => ready
                }, CtlWarn};
            {_, {found, CdevPath, IsNoIommuCdev}} ->
                DevRw = is_dev_rw(CdevPath),
                {IommuRw, IommuWarn} =
                    case IsNoIommuCdev of
                        true ->
                            {true, []};
                        false ->
                            case file:read_link_info("/dev/iommu", [raw]) of
                                {ok, _} -> {is_dev_rw("/dev/iommu"), []};
                                {error, _} -> {false, [<<"missing_device_node:/dev/iommu">>]}
                            end
                    end,
                {#{
                    device_path => list_to_binary(CdevPath),
                    accessible => DevRw andalso IommuRw,
                    state => ready
                }, IommuWarn};
            {{missing, MissingLegacy}, _} ->
                {#{}, [list_to_binary("missing_device_node:" ++ MissingLegacy)]};
            {_, {missing, MissingCdev}} ->
                {#{}, [list_to_binary("missing_device_node:" ++ MissingCdev)]};
            _ ->
                {#{}, []}
        end,
    {Fields, VDetails, Warnings};
maybe_cloud_tpu_vfio(_, _, _, _, _) ->
    {#{}, #{}, []}.

probe_usb_allowlist() ->
    list_dir_fold("/sys/bus/usb/devices", <<"usb">>, fun(Entry, {DAcc, WAcc}) ->
        case string:find(Entry, ":") =/= nomatch orelse lists:prefix("usb", Entry) of
            true ->
                {DAcc, WAcc};
            false ->
                UDir = "/sys/bus/usb/devices/" ++ Entry,
                case {read_hex_u16(UDir ++ "/idVendor"), read_hex_u16(UDir ++ "/idProduct")} of
                    {Vid, Pid} when is_integer(Vid), is_integer(Pid) ->
                        case is_known_npu_usb(Vid, Pid) of
                            false ->
                                {DAcc, WAcc};
                            true ->
                                case resolve_sysfs_realpath(UDir) of
                                    error ->
                                        {DAcc, WAcc};
                                    {ok, PhysDir} ->
                                        case {read_dec_int(PhysDir ++ "/busnum"), read_dec_int(PhysDir ++ "/devnum")} of
                                            {BusNum, DevNum} when is_integer(BusNum), BusNum > 0, is_integer(DevNum), DevNum > 0 ->
                                                DevNode = lists:flatten(io_lib:format("/dev/bus/usb/~3..0B/~3..0B", [BusNum, DevNum])),
                                                {DevAccess, WNew} = check_dev_node(DevNode),
                                                Usb0 = #{
                                                    vendor_id => Vid,
                                                    product_id => Pid,
                                                    bus_number => BusNum,
                                                    device_address => DevNum,
                                                    port_path => list_to_binary(Entry)
                                                },
                                                Usb1 = maybe_put(Usb0, bcd_device, read_hex_u16(PhysDir ++ "/bcdDevice")),
                                                Usb2 = maybe_put(Usb1, version_raw, read_trimmed(PhysDir ++ "/version")),
                                                Usb3 = maybe_put(Usb2, speed_mbps_raw, read_trimmed(PhysDir ++ "/speed")),
                                                Details0 = #{<<"linux.subsystem">> => <<"usb">>},
                                                Details1 = maybe_put_bin(Details0, <<"usb.vendor_string">>, read_trimmed(PhysDir ++ "/manufacturer")),
                                                Details2 = maybe_put_bin(Details1, <<"usb.product_string">>, read_trimmed(PhysDir ++ "/product")),
                                                Dev0 = #{
                                                    id => list_to_binary(PhysDir),
                                                    name => list_to_binary(Entry),
                                                    bus => usb,
                                                    phase => 2,
                                                    usb => Usb3,
                                                    details => Details2
                                                },
                                                Dev1 = maps:merge(Dev0, DevAccess),
                                                {[Dev1 | DAcc], WNew ++ WAcc};
                                            _ ->
                                                {DAcc, WAcc}
                                        end
                                end
                        end;
                    _ ->
                        {DAcc, WAcc}
                end
        end
    end).

%% ---------------- Strict Hardware Allowlists & Helpers ----------------

-spec is_qcom_cdsp_name(string()) -> boolean().
is_qcom_cdsp_name("cdsp" ++ Rest) ->
    lists:all(fun(C) -> C >= $0 andalso C =< $9 end, Rest);
is_qcom_cdsp_name(_) ->
    false.

is_known_npu_usb(16#1a6e, 16#089a) -> true;
is_known_npu_usb(16#18d1, 16#9302) -> true;
is_known_npu_usb(16#03e7, 16#2150) -> true;
is_known_npu_usb(16#03e7, 16#2485) -> true;
is_known_npu_usb(16#03e7, 16#f63b) -> true;
is_known_npu_usb(16#2207, 16#1808) -> true;
is_known_npu_usb(_, _) -> false.

is_known_npu_pci(16#1e60, D, _) when D =:= 16#2864; D =:= 16#45c4; D =:= 16#43a2; D =:= 16#26a2 -> true;
is_known_npu_pci(16#1ac1, 16#089a, _) -> true;
is_known_npu_pci(16#1ae0, 16#0027, S) when S =:= 16#004e; S =:= 16#004f -> true;
is_known_npu_pci(16#1ae0, D, _) when D =:= 16#005e; D =:= 16#0062; D =:= 16#0063; D =:= 16#006f; D =:= 16#0076 -> true;
is_known_npu_pci(16#8086, D, _) when D =:= 16#7d1d; D =:= 16#643e; D =:= 16#ad1d; D =:= 16#b03e; D =:= 16#fd3e; D =:= 16#d71d -> true;
is_known_npu_pci(16#1022, D, _) when D =:= 16#1502; D =:= 16#17f0; D =:= 16#17f2; D =:= 16#17f3; D =:= 16#1b0b; D =:= 16#1b0c -> true;
is_known_npu_pci(16#17cb, D, _) when D =:= 16#a100; D =:= 16#a080; D =:= 16#a110; D =:= 16#a111 -> true;
is_known_npu_pci(16#1fe9, D, _) when D =:= 16#0100; D =:= 16#0101 -> true;
is_known_npu_pci(16#1f9d, D, _) when D =:= 16#1100; D =:= 16#11aa; D =:= 16#0001 -> true;
is_known_npu_pci(16#1da3, D, _) when D =:= 16#0001; D =:= 16#1000; D =:= 16#1010; D =:= 16#1020; D =:= 16#1060; D =:= 16#1061; D =:= 16#1062; D =:= 16#1063 -> true;
is_known_npu_pci(16#1e52, D, _) when D =:= 16#faca; D =:= 16#401e; D =:= 16#b140 -> true;
is_known_npu_pci(16#1d87, 16#1808, _) -> true;
is_known_npu_pci(_, _, _) -> false.

resolve_accel_dev_node(Name) ->
    Primary = "/dev/accel/" ++ Name,
    case file:read_link_info(Primary, [raw]) of
        {ok, _} ->
            Primary;
        {error, _} ->
            Alt = "/dev/" ++ Name,
            case file:read_link_info(Alt, [raw]) of
                {ok, _} -> Alt;
                {error, _} -> Primary
            end
    end.

is_dev_rw(Path) ->
    case file:read_file_info(Path, [raw]) of
        {ok, #file_info{access = read_write}} -> true;
        _ -> false
    end.

%% Safe read-only permission check using file:read_file_info/2 without opening the device.
check_dev_node(Path) ->
    case file:read_link_info(Path, [raw]) of
        {ok, _} ->
            {#{device_path => list_to_binary(Path), accessible => is_dev_rw(Path)}, []};
        {error, _} ->
            {#{}, [list_to_binary("missing_device_node:" ++ Path)]}
    end.

resolve_class_phys_dir(ClassDir) ->
    case resolve_sysfs_realpath(ClassDir ++ "/device") of
        {ok, _} = Ok -> Ok;
        error -> resolve_sysfs_realpath(ClassDir)
    end.

-spec resolve_sysfs_realpath(string()) -> {ok, string()} | error.
resolve_sysfs_realpath(Path) ->
    case resolve_realpath(Path) of
        {ok, "/sys/" ++ _ = Resolved} -> {ok, Resolved};
        _ -> error
    end.

is_sysfs_device_symlink(Path) ->
    case file:read_link_info(Path, [raw]) of
        {ok, #file_info{type = symlink}} -> true;
        _ -> false
    end.

-spec resolve_realpath(string()) -> {ok, string()} | error.
resolve_realpath(Path) ->
    Parts = [P || P <- filename:split(Path), P =/= "/", P =/= "."],
    resolve_components("/", Parts, 32).

resolve_components(Acc, [], _Depth) ->
    case file:read_link_info(Acc, [raw]) of
        {ok, _} -> {ok, Acc};
        _ -> error
    end;
resolve_components(_Acc, _Rest, 0) ->
    error;
resolve_components(Acc, [".." | Rest], Depth) ->
    Parent = filename:dirname(Acc),
    resolve_components(Parent, Rest, Depth);
resolve_components(Acc, [Part | Rest], Depth) ->
    Candidate = filename:join(Acc, Part),
    case file:read_link_info(Candidate, [raw]) of
        {error, _} ->
            error;
        {ok, #file_info{type = symlink}} ->
            case file:read_link(Candidate) of
                {ok, Target} ->
                    TargetParts = [P || P <- filename:split(Target), P =/= "/", P =/= "."],
                    case Target of
                        [$/ | _] -> resolve_components("/", TargetParts ++ Rest, Depth - 1);
                        _ -> resolve_components(Acc, TargetParts ++ Rest, Depth - 1)
                    end;
                _ ->
                    error
            end;
        {ok, _} ->
            resolve_components(Candidate, Rest, Depth)
    end.

maybe_pci_attrs(PhysDir) ->
    case read_link_basename(PhysDir ++ "/subsystem") of
        "pci" ->
            {PciMap, Numa} = read_pci_info(PhysDir),
            {pci, PciMap, Numa};
        _ ->
            {soc, undefined, read_numa_node(PhysDir)}
    end.

read_pci_info(PciDir) ->
    Slot =
        case read_uevent_field(PciDir, <<"PCI_SLOT_NAME=">>) of
            undefined -> list_to_binary(filename:basename(PciDir));
            S -> S
        end,
    Pci0 = #{slot => Slot},
    Pci1 = maybe_put(Pci0, vendor_id, read_hex_u16(PciDir ++ "/vendor")),
    Pci2 = maybe_put(Pci1, device_id, read_hex_u16(PciDir ++ "/device")),
    Pci3 = maybe_put(Pci2, subsystem_vendor_id, read_hex_u16(PciDir ++ "/subsystem_vendor")),
    Pci4 = maybe_put(Pci3, subsystem_device_id, read_hex_u16(PciDir ++ "/subsystem_device")),
    Pci5 = maybe_put(Pci4, revision, mask_opt_int(read_hex_u32(PciDir ++ "/revision"), 16#ff)),
    Pci6 = maybe_put(Pci5, pci_class, mask_opt_int(read_hex_u32(PciDir ++ "/class"), 16#ffffff)),
    Pci7 = maybe_put(Pci6, current_link_speed_raw, read_trimmed(PciDir ++ "/current_link_speed")),
    Pci8 = maybe_put(Pci7, current_link_width, read_pci_link_width(PciDir ++ "/current_link_width")),
    Pci9 = maybe_put(Pci8, max_link_speed_raw, read_trimmed(PciDir ++ "/max_link_speed")),
    Pci10 = maybe_put(Pci9, max_link_width, read_pci_link_width(PciDir ++ "/max_link_width")),
    {Pci10, read_numa_node(PciDir)}.

read_pci_link_width(Path) ->
    case read_dec_int(Path) of
        N when is_integer(N), N >= 1, N =< 32 -> N;
        _ -> undefined
    end.

read_numa_node(Dir) ->
    case read_dec_int(Dir ++ "/numa_node") of
        N when is_integer(N), N >= 0 -> N;
        _ -> undefined
    end.

read_driver_and_version(PhysDir) ->
    case read_link_basename(PhysDir ++ "/driver") of
        undefined ->
            {undefined, undefined};
        Drv ->
            Ver = read_trimmed(PhysDir ++ "/driver/module/version"),
            {list_to_binary(Drv), Ver}
    end.

read_iommu_groups(PhysDir) ->
    case read_link_basename(PhysDir ++ "/iommu_group") of
        undefined ->
            [];
        Base ->
            try list_to_integer(Base) of
                N when N >= 0 -> [N];
                _ -> []
            catch
                _:_ -> []
            end
    end.

read_devfreq(PhysDir) ->
    DfRoot = PhysDir ++ "/devfreq",
    case lists:sort(list_dir_entries(DfRoot)) of
        [] ->
            #{};
        [First | _] ->
            DfDir = DfRoot ++ "/" ++ First,
            M0 =
                case read_trimmed(DfDir ++ "/available_frequencies") of
                    undefined ->
                        #{};
                    Bin ->
                        Vals = lists:filtermap(
                            fun(Tok) ->
                                case safe_pos_int(Tok) of
                                    Hz when is_integer(Hz), Hz >= 1000000, Hz =< 100000000000 -> {true, Hz};
                                    _ -> false
                                end
                            end,
                            string:tokens(binary_to_list(Bin), " \t\n\r")
                        ),
                        case Vals of
                            [] -> #{};
                            _ -> #{min_freq_khz => lists:min(Vals) div 1000, max_freq_khz => lists:max(Vals) div 1000}
                        end
                end,
            case read_pos_dec_int(DfDir ++ "/cur_freq") of
                Cur when is_integer(Cur), Cur >= 1000000 -> M0#{cur_freq_khz => Cur div 1000};
                _ -> M0
            end
    end.

read_ivpu_freq(PhysDir) ->
    MinMhz = read_mhz_in_range(PhysDir ++ "/freq/hw_min_freq"),
    MaxMhz =
        case read_mhz_in_range(PhysDir ++ "/freq/hw_max_freq") of
            undefined -> read_mhz_in_range(PhysDir ++ "/npu_max_frequency_mhz");
            V -> V
        end,
    CurMhz =
        case read_mhz_in_range(PhysDir ++ "/freq/current_freq") of
            undefined -> read_mhz_in_range(PhysDir ++ "/npu_current_frequency_mhz");
            V2 -> V2
        end,
    M0 = maybe_put(#{}, min_freq_khz, mhz_to_khz(MinMhz)),
    M1 = maybe_put(M0, max_freq_khz, mhz_to_khz(MaxMhz)),
    maybe_put(M1, cur_freq_khz, mhz_to_khz(CurMhz)).

read_mhz_in_range(Path) ->
    case read_pos_dec_int(Path) of
        N when is_integer(N), N >= 1, N =< 20000 -> N;
        _ -> undefined
    end.

mhz_to_khz(undefined) -> undefined;
mhz_to_khz(Mhz) -> Mhz * 1000.

mask_opt_int(N, Mask) when is_integer(N) -> N band Mask;
mask_opt_int(_, _Mask) -> undefined.

add_dev_major_minor(ClassDir, Details) ->
    case read_trimmed(ClassDir ++ "/dev") of
        undefined ->
            Details;
        Bin ->
            case binary:split(Bin, <<":">>) of
                [MajB, MinB] ->
                    case {safe_non_neg_int(binary_to_list(MajB)), safe_non_neg_int(binary_to_list(MinB))} of
                        {Maj, Min} when is_integer(Maj), is_integer(Min) ->
                            Details#{<<"linux.dev_major">> => Maj, <<"linux.dev_minor">> => Min};
                        _ ->
                            Details
                    end;
                _ ->
                    Details
            end
    end.

read_dt_compatible(PhysDir) ->
    case prim_file:read_file(PhysDir ++ "/of_node/compatible") of
        {ok, Bin} when byte_size(Bin) > 0 ->
            case binary:split(Bin, <<0>>) of
                [First | _] when byte_size(First) > 0 -> First;
                _ -> undefined
            end;
        _ ->
            undefined
    end.

read_uevent_field(Dir, Prefix) ->
    case prim_file:read_file(Dir ++ "/uevent") of
        {ok, Bin} ->
            PLen = byte_size(Prefix),
            Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global, trim_all]),
            find_prefixed_line(Lines, Prefix, PLen);
        _ ->
            undefined
    end.

find_prefixed_line([], _Prefix, _PLen) ->
    undefined;
find_prefixed_line([Line | Rest], Prefix, PLen) ->
    case byte_size(Line) > PLen andalso binary:part(Line, 0, PLen) =:= Prefix of
        true -> binary:part(Line, PLen, byte_size(Line) - PLen);
        false -> find_prefixed_line(Rest, Prefix, PLen)
    end.

read_link_basename(Path) ->
    case file:read_link(Path) of
        {ok, Target} when Target =/= "" -> filename:basename(Target);
        _ -> undefined
    end.

list_dir_entries(Dir) ->
    case prim_file:list_dir(Dir) of
        {ok, Entries} -> [E || E <- Entries, E =/= ".", E =/= ".."];
        _ -> []
    end.

list_dir_fold(Dir, Label, Fun) ->
    case prim_file:list_dir(Dir) of
        {ok, Entries} ->
            Filtered = [E || E <- Entries, E =/= ".", E =/= ".."],
            {Devs, Warnings} = lists:foldl(Fun, {[], []}, Filtered),
            {Devs, Warnings, true};
        {error, enoent} ->
            {[], [], true};
        {error, enotdir} ->
            {[], [], true};
        {error, _Reason} ->
            {[], [<<"sysfs_dir_unreadable:", Label/binary>>], false}
    end.

read_trimmed(Path) ->
    case prim_file:read_file(Path) of
        {ok, Bin} ->
            S = string:trim(binary_to_list(Bin), both, " \t\r\n\0"),
            case S of
                "" -> undefined;
                _ -> list_to_binary(S)
            end;
        _ ->
            undefined
    end.

read_hex_u16(Path) ->
    case read_hex_u32(Path) of
        N when is_integer(N) -> N band 16#ffff;
        _ -> undefined
    end.

read_hex_u32(Path) ->
    case read_trimmed(Path) of
        undefined ->
            undefined;
        Bin ->
            S0 = string:lowercase(binary_to_list(Bin)),
            S =
                case S0 of
                    "0x" ++ Rest -> Rest;
                    _ -> S0
                end,
            try list_to_integer(S, 16) of
                N when N >= 0 -> N;
                _ -> undefined
            catch
                _:_ -> undefined
            end
    end.

read_dec_int(Path) ->
    case read_trimmed(Path) of
        undefined ->
            undefined;
        Bin ->
            try list_to_integer(binary_to_list(Bin)) of
                N -> N
            catch
                _:_ -> undefined
            end
    end.

read_pos_dec_int(Path) ->
    case read_dec_int(Path) of
        N when is_integer(N), N > 0 -> N;
        _ -> undefined
    end.

safe_pos_int(Str) ->
    try list_to_integer(Str) of
        N when N > 0 -> N;
        _ -> undefined
    catch
        _:_ -> undefined
    end.

safe_non_neg_int(Str) ->
    try list_to_integer(Str) of
        N when N >= 0 -> N;
        _ -> undefined
    catch
        _:_ -> undefined
    end.

maybe_put(Map, _K, undefined) -> Map;
maybe_put(Map, K, V) -> Map#{K => V}.

maybe_put_bin(Map, _K, undefined) -> Map;
maybe_put_bin(Map, _K, <<>>) -> Map;
maybe_put_bin(Map, K, V) when is_binary(V) -> Map#{K => V}.
