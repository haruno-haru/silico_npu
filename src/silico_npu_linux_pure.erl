-module(silico_npu_linux_pure).

-include_lib("kernel/include/file.hrl").

-export([
    probe_raw/0,
    resolve_realpath/1,
    resolve_sysfs_realpath/1,
    is_qcom_cdsp_name/1,
    is_allowlisted_pci_device/4,
    is_safe_dev_token/1,
    extract_nvdla_name_from_entry/1,
    resolve_nvdla_name/2,
    read_matching_nvdla_compatible/1,
    probe_tegra_nvdla_dir/3,
    probe_platform_nvdla_dir/3,
    resolve_edgetpu_class_phys_dir/2,
    read_matching_edgetpu_compatible/1,
    probe_edgetpu_class_dir/3,
    probe_edgetpu_platform_driver_dir/3,
    probe_platform_edgetpu_dir/3,
    read_pci_info/1,
    read_dev_major_minor/1,
    format_usb_dev_node/2,
    list_dir_entries_checked/2
]).

-define(MAX_U32, 16#ffffffff).
-define(MAX_U64, 16#ffffffffffffffff).
-define(MAX_NUMERIC_FILE_BYTES, 127).
-define(MAX_EDGETPU_FW_VERSION_BYTES, 255).
-define(MAX_EDGETPU_FW_TYPE_BYTES, 63).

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
                    Probes = [
                        fun probe_accel/0,
                        fun probe_hailo/0,
                        fun() -> probe_chardev_class("hailo1x", none, false, true) end,
                        fun() -> probe_chardev_class("apex", none, false, false) end,
                        fun() -> probe_chardev_class("tenstorrent", none, true, false) end,
                        fun() -> probe_chardev_class("metis", none, false, false) end,
                        fun() -> probe_chardev_class("memx_pcie", none, false, false) end,
                        fun() -> probe_chardev_class("habanalabs", "hl_controlD", false, false) end,
                        fun probe_rknpu_bsp/0,
                        fun probe_armchina_aipu/0,
                        fun probe_tegra_nvdla/0,
                        fun probe_edgetpu_class/0,
                        fun probe_edgetpu_platform_driver/0,
                        fun probe_remoteproc_cdsp/0,
                        fun probe_platform_nvdla/0,
                        fun probe_platform_edgetpu/0,
                        fun probe_pci_allowlist/0,
                        fun probe_usb_allowlist/0
                    ],
                    {DevsRev, WarningsRev, Complete} = lists:foldl(
                        fun(ProbeFun, {DAcc, WAcc, CAcc}) ->
                            {Devs, Warns, Comp} = ProbeFun(),
                            {[Devs | DAcc], [Warns | WAcc], CAcc andalso Comp}
                        end,
                        {[], [], true},
                        Probes
                    ),
                    Base = #{
                        os => maps:get(os, Host),
                        arch => maps:get(arch, Host),
                        complete => Complete,
                        warnings => lists:append(lists:reverse(WarningsRev)),
                        raw_devices => lists:append(lists:reverse(DevsRev))
                    },
                    {ok, maybe_put(Base, kernel_release, KernelRel)}
            end;
        _ ->
            {error, unsupported_os}
    end.

%% ---------------- Phase 1: Bound NPU Devices ----------------

probe_accel() ->
    list_dir_fold_complete("/sys/class/accel", <<"accel">>, fun(Name, {DAcc, WAcc, CAcc}) ->
        case lists:prefix("accel_controlD", Name) of
            true ->
                {DAcc, WAcc, CAcc};
            false ->
                CDir = "/sys/class/accel/" ++ Name,
                case resolve_class_phys_dir(CDir) of
                    error ->
                        {DAcc, [<<"vanished_sysfs_device:accel">> | WAcc], CAcc};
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
                        {DrvF, DrvVerF, CoresOpt, GroupsF, Claimed, DetailsF, WRocket, RocketComplete} =
                            case {Drv, maps:get(<<"linux.modalias">>, Details2, undefined)} of
                                {undefined, <<"platform:rknn">>} ->
                                    enrich_rocket_rknn(Groups0, Details2);
                                _ ->
                                    {Drv, DrvVer, undefined, Groups0, [], Details2, [], true}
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
                        {[Dev6 | DAcc], lists:reverse(WNew ++ WRocket, WAcc), CAcc andalso RocketComplete}
                end
        end
    end).

enrich_rocket_rknn(Groups0, Details0) ->
    Dir = "/sys/bus/platform/drivers/rocket",
    case list_dir_entries_checked(Dir, <<"rocket">>) of
        {[], Warnings, Complete} ->
            {undefined, undefined, undefined, Groups0, [], Details0, Warnings, Complete};
        {Entries, Warnings, Complete} ->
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
                    {undefined, undefined, undefined, Groups0, [], Details0, Warnings, Complete};
                Cnt ->
                    DrvVer = read_trimmed(Dir ++ "/module/version"),
                    Details1 = Details0#{<<"linux.core_nodes">> => CoreNames},
                    Details2 =
                        case maps:is_key(<<"dt.compatible">>, Details1) of
                            true -> Details1;
                            false -> maybe_put_bin(Details1, <<"dt.compatible">>, CompatOpt)
                        end,
                    {<<"rocket">>, DrvVer, Cnt, Groups, Claimed, Details2, Warnings, Complete}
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
    case Matches of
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
    list_dir_fold_complete(Dir, <<"armchina">>, fun(Entry, {DAcc, WAcc, CAcc}) ->
        EntryPath = Dir ++ "/" ++ Entry,
        case Entry =:= "module" orelse not is_sysfs_device_symlink(EntryPath) of
            true ->
                {DAcc, WAcc, CAcc};
            false ->
                case resolve_sysfs_realpath(EntryPath) of
                    error ->
                        {DAcc, WAcc, CAcc};
                    {ok, PhysDir} ->
                        {DevAccess, WNew} = check_dev_node("/dev/aipu"),
                        {Drv, DrvVer} = read_driver_and_version(PhysDir),
                        DfMap = read_devfreq(PhysDir),
                        Details0 = add_dev_major_minor("/sys/class/misc/aipu", #{<<"linux.subsystem">> => <<"misc">>}),
                        Details1 = maybe_put_bin(Details0, <<"acpi.hid">>, read_trimmed(PhysDir ++ "/firmware_node/hid")),
                        Details2 = maybe_put_bin(Details1, <<"linux.modalias">>, read_trimmed(PhysDir ++ "/modalias")),
                        Details3 = maybe_put_bin(Details2, <<"dt.compatible">>, read_dt_compatible(PhysDir)),
                        {PhysEntries, WCore, CoreComplete} = list_dir_entries_checked(PhysDir, <<"armchina_cores">>),
                        CoreEntries = [E || E <- PhysEntries, lists:prefix("CIXH4010:", E)],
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
                        {[Dev5 | DAcc], lists:reverse(WNew ++ WCore, WAcc), CAcc andalso CoreComplete}
                end
        end
    end).

probe_tegra_nvdla() ->
    probe_tegra_nvdla_dir("/sys/bus/platform/drivers/nvdla", "/dev", fun resolve_sysfs_realpath/1).

-spec probe_tegra_nvdla_dir(string(), string(), fun((string()) -> {ok, string()} | error)) ->
    {[map()], [binary()], boolean()}.
probe_tegra_nvdla_dir(Dir, DevRoot, ResolvePathFun) ->
    list_dir_fold(Dir, <<"nvdla">>, fun(Entry, {DAcc, WAcc}) ->
        EntryPath = Dir ++ "/" ++ Entry,
        case Entry =:= "module" orelse not is_sysfs_device_symlink(EntryPath) of
            true ->
                {DAcc, WAcc};
            false ->
                case ResolvePathFun(EntryPath) of
                    error ->
                        {DAcc, WAcc};
                    {ok, PhysDir} ->
                        case has_accel_subdir(PhysDir) of
                            true ->
                                {DAcc, WAcc};
                            false ->
                                InstName = resolve_nvdla_name(PhysDir, Entry),
                                {DevNodeOpt, ClassDirOpt} = resolve_nvdla_dev_info(PhysDir, InstName, DevRoot),
                                {DevAccess, WNew} =
                                    case DevNodeOpt of
                                        undefined -> {#{}, []};
                                        DevNode -> check_dev_node(DevNode)
                                    end,
                                Details0 =
                                    case ClassDirOpt of
                                        undefined -> #{<<"linux.subsystem">> => <<"platform">>};
                                        ClassDir -> add_dev_major_minor(ClassDir, #{<<"linux.subsystem">> => <<"platform">>})
                                    end,
                                Dev = build_tegra_nvdla_device(
                                    PhysDir, InstName, 1, ready, DevAccess, Details0, undefined
                                ),
                                {[Dev | DAcc], WNew ++ WAcc}
                        end
                end
        end
    end).

probe_edgetpu_class() ->
    probe_edgetpu_class_dir("/sys/class/edgetpu", "/dev", fun resolve_sysfs_realpath/1).

-spec probe_edgetpu_class_dir(string(), string(), fun((string()) -> {ok, string()} | error)) ->
    {[map()], [binary()], boolean()}.
probe_edgetpu_class_dir(ClassRoot, DevRoot, ResolvePathFun) ->
    case list_dir_entries_checked(ClassRoot, <<"edgetpu">>) of
        {Entries, [], true} ->
            {GroupedMap, WarningsRev} = lists:foldl(
                fun(Entry, {GAcc, WAcc}) ->
                    CDir = ClassRoot ++ "/" ++ Entry,
                    case resolve_edgetpu_class_phys_dir(CDir, ResolvePathFun) of
                        error ->
                            {GAcc, [<<"vanished_sysfs_device:edgetpu">> | WAcc]};
                        {ok, PhysDir} ->
                            Prev = maps:get(PhysDir, GAcc, []),
                            {GAcc#{PhysDir => [Entry | Prev]}, WAcc}
                    end
                end,
                {#{}, []},
                Entries
            ),
            PhysDirs = lists:sort(maps:keys(GroupedMap)),
            {DevsRev, AllWarnsRev} = lists:foldl(
                fun(PhysDir, {DAcc, WAcc}) ->
                    ClassEntries = lists:sort(maps:get(PhysDir, GroupedMap)),
                    {Bus, PciMap, Numa} = maybe_pci_attrs(PhysDir),
                    InstName = resolve_edgetpu_class_name(PhysDir, Bus, ClassEntries),
                    {DevNode, PrimaryClassDir} = resolve_edgetpu_dev_info(
                        ClassRoot, DevRoot, InstName, ClassEntries
                    ),
                    {DevAccess, WNew} = check_dev_node(DevNode),
                    Details0 =
                        case PrimaryClassDir of
                            undefined -> #{<<"linux.subsystem">> => <<"edgetpu">>};
                            CPath -> add_dev_major_minor(CPath, #{<<"linux.subsystem">> => <<"edgetpu">>})
                        end,
                    Dev0 = build_edgetpu_device(
                        PhysDir, InstName, Bus, 1, ready, DevAccess, Details0,
                        PrimaryClassDir, undefined, undefined, undefined
                    ),
                    Dev1 = maybe_put(Dev0, pci, PciMap),
                    Dev2 = maybe_put(Dev1, numa_node, Numa),
                    {[Dev2 | DAcc], lists:reverse(WNew, WAcc)}
                end,
                {[], WarningsRev},
                PhysDirs
            ),
            {lists:reverse(DevsRev), lists:reverse(AllWarnsRev), true};
        {_, Warnings, Complete} ->
            {[], Warnings, Complete}
    end.

probe_edgetpu_platform_driver() ->
    probe_edgetpu_platform_driver_dir(
        "/sys/bus/platform/drivers/edgetpu_platform", "/dev", fun resolve_sysfs_realpath/1
    ).

-spec probe_edgetpu_platform_driver_dir(string(), string(), fun((string()) -> {ok, string()} | error)) ->
    {[map()], [binary()], boolean()}.
probe_edgetpu_platform_driver_dir(DrvDir, DevRoot, ResolvePathFun) ->
    DrvFallback = list_to_binary(filename:basename(DrvDir)),
    DrvVerFallback = read_trimmed(DrvDir ++ "/module/version"),
    list_dir_fold(DrvDir, <<"edgetpu_platform">>, fun(Entry, {DAcc, WAcc}) ->
        EntryPath = DrvDir ++ "/" ++ Entry,
        case Entry =:= "module" orelse not is_sysfs_device_symlink(EntryPath) of
            true ->
                {DAcc, WAcc};
            false ->
                case ResolvePathFun(EntryPath) of
                    error ->
                        {DAcc, WAcc};
                    {ok, PhysDir} ->
                        InstName = resolve_nvdla_name(PhysDir, Entry),
                        {DevNode, _} = resolve_edgetpu_dev_info(none, DevRoot, InstName, []),
                        {DevAccess, WNew} = check_dev_node(DevNode),
                        Details0 = #{<<"linux.subsystem">> => <<"platform">>},
                        Dev = build_edgetpu_device(
                            PhysDir, InstName, soc, 1, ready, DevAccess, Details0,
                            undefined, undefined, DrvFallback, DrvVerFallback
                        ),
                        {[Dev | DAcc], WNew ++ WAcc}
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

%% ---------------- Phase 2: Explicit-Allowlist Platform, PCI & USB ----------------

probe_platform_nvdla() ->
    probe_platform_nvdla_dir("/sys/bus/platform/devices", "/dev", fun resolve_sysfs_realpath/1).

-spec probe_platform_nvdla_dir(string(), string(), fun((string()) -> {ok, string()} | error)) ->
    {[map()], [binary()], boolean()}.
probe_platform_nvdla_dir(Dir, DevRoot, ResolvePathFun) ->
    list_dir_fold(Dir, <<"platform">>, fun(Entry, {DAcc, WAcc}) ->
        PDir = Dir ++ "/" ++ Entry,
        MatchedCompat = read_matching_nvdla_compatible(PDir),
        IsMatch =
            case MatchedCompat of
                undefined ->
                    case read_link_basename(PDir ++ "/driver") of
                        undefined -> false;
                        DrvStr -> silico_npu_ids:is_nvidia_nvdla_driver(list_to_binary(DrvStr))
                    end;
                _ ->
                    true
            end,
        case IsMatch of
            false ->
                {DAcc, WAcc};
            true ->
                case ResolvePathFun(PDir) of
                    error ->
                        {DAcc, WAcc};
                    {ok, PhysDir} ->
                        InstName = resolve_nvdla_name(PhysDir, Entry),
                        {Drv, _DrvVer} = read_driver_and_version(PhysDir),
                        {State, DevAccess, Details0} =
                            case Drv =/= undefined andalso not has_accel_subdir(PhysDir) of
                                true ->
                                    case resolve_nvdla_dev_info(PhysDir, InstName, DevRoot) of
                                        {DevNode, ClassDirOpt} when is_list(DevNode) ->
                                            case file:read_link_info(DevNode, [raw]) of
                                                {ok, _} ->
                                                    D0 =
                                                        case ClassDirOpt of
                                                            undefined ->
                                                                #{<<"linux.subsystem">> => <<"platform">>};
                                                            ClassDir ->
                                                                add_dev_major_minor(
                                                                    ClassDir,
                                                                    #{<<"linux.subsystem">> => <<"platform">>}
                                                                )
                                                        end,
                                                    {ready,
                                                     #{
                                                         device_path => list_to_binary(DevNode),
                                                         accessible => is_dev_rw(DevNode)
                                                     },
                                                     D0};
                                                {error, _} ->
                                                    {unknown, #{}, #{<<"linux.subsystem">> => <<"platform">>}}
                                            end;
                                        _ ->
                                            {unknown, #{}, #{<<"linux.subsystem">> => <<"platform">>}}
                                    end;
                                false ->
                                    {unknown, #{}, #{<<"linux.subsystem">> => <<"platform">>}}
                            end,
                        Dev = build_tegra_nvdla_device(
                            PhysDir, InstName, 2, State, DevAccess, Details0, MatchedCompat
                        ),
                        {[Dev | DAcc], WAcc}
                end
        end
    end).

build_tegra_nvdla_device(PhysDir, InstName, Phase, State, DevAccess, Details0, MatchedCompat) ->
    {Drv, DrvVer} = read_driver_and_version(PhysDir),
    DfMap = read_devfreq(PhysDir),
    DtCompat =
        case MatchedCompat of
            undefined ->
                case read_matching_nvdla_compatible(PhysDir) of
                    undefined ->
                        case read_dt_compatible(PhysDir) of
                            undefined -> read_uevent_field(PhysDir, <<"OF_COMPATIBLE_0=">>);
                            C -> C
                        end;
                    M ->
                        M
                end;
            M ->
                M
        end,
    Details1 = maybe_put_bin(Details0, <<"linux.modalias">>, read_trimmed(PhysDir ++ "/modalias")),
    Details2 = maybe_put_bin(Details1, <<"dt.compatible">>, DtCompat),
    Details3 = maybe_put_bin(
        Details2,
        <<"linux.power_runtime_status">>,
        read_trimmed(PhysDir ++ "/power/runtime_status")
    ),
    Dev0 = maps:merge(DfMap, #{
        id => list_to_binary(PhysDir),
        name => list_to_binary(InstName),
        bus => soc,
        phase => Phase,
        state => State,
        iommu_groups => read_iommu_groups(PhysDir),
        details => Details3
    }),
    Dev1 = maps:merge(Dev0, DevAccess),
    Dev2 = maybe_put(Dev1, driver, Drv),
    Dev3 = maybe_put(Dev2, driver_version, DrvVer),
    maybe_put(Dev3, numa_node, read_numa_node(PhysDir)).

probe_platform_edgetpu() ->
    probe_platform_edgetpu_dir("/sys/bus/platform/devices", "/dev", fun resolve_sysfs_realpath/1).

-spec probe_platform_edgetpu_dir(string(), string(), fun((string()) -> {ok, string()} | error)) ->
    {[map()], [binary()], boolean()}.
probe_platform_edgetpu_dir(Dir, DevRoot, ResolvePathFun) ->
    list_dir_fold(Dir, <<"platform">>, fun(Entry, {DAcc, WAcc}) ->
        PDir = Dir ++ "/" ++ Entry,
        MatchedCompat = read_matching_edgetpu_compatible(PDir),
        IsMatch =
            case MatchedCompat of
                undefined ->
                    case read_link_basename(PDir ++ "/driver") of
                        DrvStr when is_list(DrvStr) ->
                            case silico_npu_ids:is_google_edgetpu_driver(list_to_binary(DrvStr)) of
                                true -> true;
                                false -> is_google_edgetpu_platform_node(PDir, Entry)
                            end;
                        undefined ->
                            is_google_edgetpu_platform_node(PDir, Entry)
                    end;
                _ ->
                    true
            end,
        case IsMatch of
            false ->
                {DAcc, WAcc};
            true ->
                case ResolvePathFun(PDir) of
                    error ->
                        {DAcc, WAcc};
                    {ok, PhysDir} ->
                        InstName = resolve_nvdla_name(PhysDir, Entry),
                        {Drv, _DrvVer} = read_driver_and_version(PhysDir),
                        {State, DevAccess} =
                            case Drv =/= undefined of
                                true ->
                                    {DevNode, _} = resolve_edgetpu_dev_info(none, DevRoot, InstName, []),
                                    case file:read_link_info(DevNode, [raw]) of
                                        {ok, _} ->
                                            {ready, #{
                                                device_path => list_to_binary(DevNode),
                                                accessible => is_dev_rw(DevNode)
                                            }};
                                        {error, _} ->
                                            {unknown, #{}}
                                    end;
                                false ->
                                    {unknown, #{}}
                            end,
                        Details0 = #{<<"linux.subsystem">> => <<"platform">>},
                        Dev = build_edgetpu_device(
                            PhysDir, InstName, soc, 2, State, DevAccess, Details0,
                            undefined, MatchedCompat, undefined, undefined
                        ),
                        {[Dev | DAcc], WAcc}
                end
        end
    end).

build_edgetpu_device(
    PhysDir, InstName, Bus, Phase, State, DevAccess, Details0,
    PrimaryClassDir, MatchedCompat, DrvFallback, DrvVerFallback
) ->
    {Drv0, DrvVer0} = read_driver_and_version(PhysDir),
    Drv = case Drv0 of undefined -> DrvFallback; _ -> Drv0 end,
    DrvVer = case DrvVer0 of undefined -> DrvVerFallback; _ -> DrvVer0 end,
    DfMap = read_devfreq(PhysDir),
    DtCompat =
        case MatchedCompat of
            undefined ->
                case read_matching_edgetpu_compatible(PhysDir) of
                    undefined ->
                        case read_dt_compatible(PhysDir) of
                            undefined -> read_uevent_field(PhysDir, <<"OF_COMPATIBLE_0=">>);
                            C -> C
                        end;
                    M ->
                        M
                end;
            M ->
                M
        end,
    FwVersion = read_edgetpu_attr(PhysDir, PrimaryClassDir, "firmware_version", ?MAX_EDGETPU_FW_VERSION_BYTES),
    FwType = read_edgetpu_attr(PhysDir, PrimaryClassDir, "firmware_type", ?MAX_EDGETPU_FW_TYPE_BYTES),
    Details1 = maybe_put_bin(Details0, <<"linux.modalias">>, read_trimmed(PhysDir ++ "/modalias")),
    Details2 = maybe_put_bin(Details1, <<"dt.compatible">>, DtCompat),
    Details3 = maybe_put_bin(
        Details2,
        <<"linux.power_runtime_status">>,
        read_trimmed(PhysDir ++ "/power/runtime_status")
    ),
    Details4 = maybe_put_bin(Details3, <<"edgetpu.firmware_version">>, FwVersion),
    Details5 = maybe_put_bin(Details4, <<"edgetpu.firmware_type">>, FwType),
    Dev0 = maps:merge(DfMap, #{
        id => list_to_binary(PhysDir),
        name => list_to_binary(InstName),
        bus => Bus,
        phase => Phase,
        state => State,
        iommu_groups => read_iommu_groups(PhysDir),
        details => Details5
    }),
    Dev1 = maps:merge(Dev0, DevAccess),
    Dev2 = maybe_put(Dev1, driver, Drv),
    Dev3 = maybe_put(Dev2, driver_version, DrvVer),
    maybe_put(Dev3, numa_node, read_numa_node(PhysDir)).

probe_pci_allowlist() ->
    list_dir_fold("/sys/bus/pci/devices", <<"pci">>, fun(Slot, {DAcc, WAcc}) ->
        PDir = "/sys/bus/pci/devices/" ++ Slot,
        case {read_hex_u16(PDir ++ "/vendor"), read_hex_u16(PDir ++ "/device")} of
            {Vid, Did} when is_integer(Vid), is_integer(Did) ->
                Sdid = read_hex_u16(PDir ++ "/subsystem_device"),
                PClass = read_hex_u32(PDir ++ "/class"),
                case is_allowlisted_pci_device(Vid, Did, Sdid, PClass) of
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
        case list_dir_entries(PhysDir ++ "/vfio-dev") of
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
                        case silico_npu_ids:is_known_npu_usb(Vid, Pid) of
                            false ->
                                {DAcc, WAcc};
                            true ->
                                case resolve_sysfs_realpath(UDir) of
                                    error ->
                                        {DAcc, WAcc};
                                    {ok, PhysDir} ->
                                        case {read_u64_dec(PhysDir ++ "/busnum"), read_u64_dec(PhysDir ++ "/devnum")} of
                                            {BusNum, DevNum} when is_integer(BusNum), BusNum > 0, is_integer(DevNum), DevNum > 0 ->
                                                DevNode = format_usb_dev_node(BusNum, DevNum),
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

-spec format_usb_dev_node(pos_integer(), pos_integer()) -> string().
format_usb_dev_node(BusNum, DevNum) when is_integer(BusNum), BusNum > 0, is_integer(DevNum), DevNum > 0 ->
    "/dev/bus/usb/" ++ pad_dec3(BusNum) ++ "/" ++ pad_dec3(DevNum).

pad_dec3(N) ->
    S = integer_to_list(N),
    case length(S) of
        1 -> "00" ++ S;
        2 -> "0" ++ S;
        _ -> S
    end.

%% ---------------- Strict Hardware Allowlists & Helpers ----------------

-spec is_qcom_cdsp_name(string()) -> boolean().
is_qcom_cdsp_name("cdsp" ++ Rest) ->
    lists:all(fun(C) -> C >= $0 andalso C =< $9 end, Rest);
is_qcom_cdsp_name(_) ->
    false.

-spec is_allowlisted_pci_device(
    non_neg_integer() | undefined,
    non_neg_integer() | undefined,
    non_neg_integer() | undefined,
    non_neg_integer() | undefined
) -> boolean().
is_allowlisted_pci_device(Vid, Did, Sdid, PClass) when is_integer(Vid), is_integer(Did) ->
    IsBridge = is_integer(PClass) andalso ((PClass bsr 16) band 16#ff) =:= 16#06,
    (not IsBridge) andalso silico_npu_ids:is_known_npu_pci(Vid, Did, Sdid);
is_allowlisted_pci_device(_, _, _, _) ->
    false.

-spec is_safe_dev_token(string() | binary() | term()) -> boolean().
is_safe_dev_token(Bin) when is_binary(Bin) ->
    is_safe_dev_token(binary_to_list(Bin));
is_safe_dev_token("") ->
    false;
is_safe_dev_token(".") ->
    false;
is_safe_dev_token("..") ->
    false;
is_safe_dev_token(Str) when is_list(Str) ->
    length(Str) =< 128 andalso
        lists:all(
            fun(C) ->
                (C >= $a andalso C =< $z) orelse
                    (C >= $A andalso C =< $Z) orelse
                    (C >= $0 andalso C =< $9) orelse
                    C =:= $. orelse C =:= $_ orelse C =:= $-
            end,
            Str
        );
is_safe_dev_token(_) ->
    false.

-spec extract_nvdla_name_from_entry(string()) -> string() | undefined.
extract_nvdla_name_from_entry(Entry) when is_list(Entry) ->
    Trimmed =
        case string:split(Entry, "@") of
            [Before, _] -> Before;
            [Only] -> Only
        end,
    case after_last_sep(Trimmed, none) of
        S when is_list(S), S =/= "" ->
            case is_safe_dev_token(S) of
                true -> S;
                false ->
                    case is_safe_dev_token(Trimmed) of
                        true -> Trimmed;
                        false -> undefined
                    end
            end;
        _ ->
            case is_safe_dev_token(Trimmed) of
                true -> Trimmed;
                false -> undefined
            end
    end.

after_last_sep([], Acc) ->
    Acc;
after_last_sep([C | Rest], _Acc) when C =:= $.; C =:= $: ->
    after_last_sep(Rest, Rest);
after_last_sep([_ | Rest], Acc) ->
    after_last_sep(Rest, Acc).

-spec resolve_nvdla_name(string(), string()) -> string().
resolve_nvdla_name(PhysDir, Entry) ->
    case read_uevent_field(PhysDir, <<"OF_NAME=">>) of
        OfBin when is_binary(OfBin) ->
            OfStr = binary_to_list(OfBin),
            case is_safe_dev_token(OfStr) of
                true -> OfStr;
                false -> resolve_nvdla_name_fallback(PhysDir, Entry)
            end;
        undefined ->
            resolve_nvdla_name_fallback(PhysDir, Entry)
    end.

resolve_nvdla_name_fallback(PhysDir, Entry) ->
    case read_trimmed(PhysDir ++ "/of_node/name") of
        NodeBin when is_binary(NodeBin) ->
            NodeStr = binary_to_list(NodeBin),
            case is_safe_dev_token(NodeStr) of
                true -> NodeStr;
                false -> resolve_nvdla_name_from_entry(Entry)
            end;
        undefined ->
            resolve_nvdla_name_from_entry(Entry)
    end.

resolve_nvdla_name_from_entry(Entry) ->
    case extract_nvdla_name_from_entry(Entry) of
        undefined -> Entry;
        Name -> Name
    end.

has_accel_subdir(PhysDir) ->
    filelib:is_dir(PhysDir ++ "/accel").

find_host1x_nvdla_class_dir(PhysDir) ->
    ParentBase = filename:basename(filename:dirname(PhysDir)),
    CandDirs =
        case string:find(ParentBase, "host1x") =/= nomatch of
            true ->
                case ParentBase of
                    "host1x" -> [PhysDir ++ "/host1x"];
                    _ -> [PhysDir ++ "/" ++ ParentBase, PhysDir ++ "/host1x"]
                end;
            false ->
                [PhysDir ++ "/host1x"]
        end,
    find_first_nvhost_class_dir(CandDirs).

find_first_nvhost_class_dir([]) ->
    none;
find_first_nvhost_class_dir([SubDir | Rest]) ->
    Matches = [
        E || E <- list_dir_entries(SubDir),
             lists:prefix("nvhost-", E),
             not lists:prefix("nvhost-ctrl-", E),
             is_safe_dev_token(E)
    ],
    case Matches of
        [DevBase | _] -> {ok, DevBase, SubDir ++ "/" ++ DevBase};
        [] -> find_first_nvhost_class_dir(Rest)
    end.

resolve_nvdla_dev_info(PhysDir, InstName, DevRoot) ->
    case find_host1x_nvdla_class_dir(PhysDir) of
        {ok, DevBase, ClassDir} ->
            Primary = DevRoot ++ "/" ++ DevBase,
            case file:read_link_info(Primary, [raw]) of
                {ok, _} ->
                    {Primary, ClassDir};
                {error, _} ->
                    case is_safe_dev_token(InstName) of
                        true ->
                            Alt = DevRoot ++ "/" ++ InstName,
                            case Alt =/= Primary andalso element(1, file:read_link_info(Alt, [raw])) =:= ok of
                                true -> {Alt, ClassDir};
                                false -> {Primary, ClassDir}
                            end;
                        false ->
                            {Primary, ClassDir}
                    end
            end;
        none ->
            case is_safe_dev_token(InstName) of
                false ->
                    {undefined, undefined};
                true ->
                    DevBase =
                        case lists:prefix("nvhost-", InstName) of
                            true -> InstName;
                            false -> "nvhost-" ++ InstName
                        end,
                    Primary = DevRoot ++ "/" ++ DevBase,
                    Alt = DevRoot ++ "/" ++ InstName,
                    Chosen =
                        case file:read_link_info(Primary, [raw]) of
                            {ok, _} ->
                                Primary;
                            {error, _} ->
                                case Alt =/= Primary andalso element(1, file:read_link_info(Alt, [raw])) =:= ok of
                                    true -> Alt;
                                    false -> Primary
                                end
                        end,
                    {Chosen, "/sys/class/misc/" ++ filename:basename(Chosen)}
            end
    end.

-spec read_matching_nvdla_compatible(string()) -> binary() | undefined.
read_matching_nvdla_compatible(DevDir) ->
    case prim_file:read_file(DevDir ++ "/of_node/compatible") of
        {ok, Bin} when byte_size(Bin) > 0 ->
            Parts = binary:split(Bin, <<0>>, [global]),
            find_first_nvdla_compatible(Parts);
        {ok, <<>>} ->
            undefined;
        {error, _} ->
            read_uevent_matching_nvdla_compatible(DevDir)
    end.

find_first_nvdla_compatible([]) ->
    undefined;
find_first_nvdla_compatible([<<>> | Rest]) ->
    find_first_nvdla_compatible(Rest);
find_first_nvdla_compatible([Entry | Rest]) ->
    case silico_npu_ids:is_nvidia_nvdla_compatible(Entry) of
        true -> Entry;
        false -> find_first_nvdla_compatible(Rest)
    end.

read_uevent_matching_nvdla_compatible(Dir) ->
    case prim_file:read_file(Dir ++ "/uevent") of
        {ok, Bin} ->
            Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global, trim_all]),
            find_matching_of_compatible_line(Lines);
        _ ->
            undefined
    end.

find_matching_of_compatible_line([]) ->
    undefined;
find_matching_of_compatible_line([<<"OF_COMPATIBLE_", Rest/binary>> | Tail]) ->
    case parse_of_compat_val(Rest) of
        {ok, Val} ->
            case silico_npu_ids:is_nvidia_nvdla_compatible(Val) of
                true -> Val;
                false -> find_matching_of_compatible_line(Tail)
            end;
        error ->
            find_matching_of_compatible_line(Tail)
    end;
find_matching_of_compatible_line([_ | Tail]) ->
    find_matching_of_compatible_line(Tail).

parse_of_compat_val(Bin) ->
    case binary:split(Bin, <<"=">>) of
        [Idx, Val] when byte_size(Idx) > 0, byte_size(Val) > 0 ->
            case all_digits(binary_to_list(Idx)) of
                true -> {ok, Val};
                false -> error
            end;
        _ ->
            error
    end.

-spec resolve_edgetpu_class_phys_dir(string(), fun((string()) -> {ok, string()} | error)) ->
    {ok, string()} | error.
resolve_edgetpu_class_phys_dir(ClassDir, ResolvePathFun) ->
    case ResolvePathFun(ClassDir ++ "/device") of
        {ok, _} = Ok ->
            Ok;
        error ->
            case resolve_edgetpu_class_symlink_phys(ClassDir, ResolvePathFun) of
                {ok, _} = Ok2 -> Ok2;
                error -> ResolvePathFun(ClassDir)
            end
    end.

resolve_edgetpu_class_symlink_phys(ClassDir, ResolvePathFun) ->
    case file:read_link(ClassDir) of
        {ok, Target} when Target =/= "" ->
            BaseParts =
                case Target of
                    [$/ | _] -> [];
                    _ -> [P || P <- filename:split(filename:dirname(ClassDir)), P =/= "/", P =/= "."]
                end,
            TargetParts = [P || P <- filename:split(Target), P =/= "/", P =/= "."],
            NormParts = normalize_lexical_parts(BaseParts ++ TargetParts, []),
            case lists:reverse(NormParts) of
                [_Entry, "edgetpu" | ParentRev] when ParentRev =/= [] ->
                    Candidate = "/" ++ string:join(lists:reverse(ParentRev), "/"),
                    ResolvePathFun(Candidate);
                _ ->
                    error
            end;
        _ ->
            error
    end.

normalize_lexical_parts([], Acc) ->
    lists:reverse(Acc);
normalize_lexical_parts([".." | Rest], [_ | Acc]) ->
    normalize_lexical_parts(Rest, Acc);
normalize_lexical_parts([".." | Rest], []) ->
    normalize_lexical_parts(Rest, []);
normalize_lexical_parts([P | Rest], Acc) ->
    normalize_lexical_parts(Rest, [P | Acc]).

resolve_edgetpu_class_name(PhysDir, soc, ClassEntries) ->
    case read_uevent_field(PhysDir, <<"OF_NAME=">>) of
        OfBin when is_binary(OfBin) ->
            OfStr = binary_to_list(OfBin),
            case is_safe_dev_token(OfStr) of
                true -> OfStr;
                false -> resolve_edgetpu_class_name_of_node(PhysDir, ClassEntries)
            end;
        undefined ->
            resolve_edgetpu_class_name_of_node(PhysDir, ClassEntries)
    end;
resolve_edgetpu_class_name(_PhysDir, _Bus, ClassEntries) ->
    pick_primary_edgetpu_class_entry(ClassEntries).

resolve_edgetpu_class_name_of_node(PhysDir, ClassEntries) ->
    case read_trimmed(PhysDir ++ "/of_node/name") of
        NodeBin when is_binary(NodeBin) ->
            NodeStr = binary_to_list(NodeBin),
            case is_safe_dev_token(NodeStr) of
                true -> NodeStr;
                false -> resolve_edgetpu_class_name_phys_base(PhysDir, ClassEntries)
            end;
        undefined ->
            resolve_edgetpu_class_name_phys_base(PhysDir, ClassEntries)
    end.

resolve_edgetpu_class_name_phys_base(PhysDir, ClassEntries) ->
    case extract_nvdla_name_from_entry(filename:basename(PhysDir)) of
        Cand when is_list(Cand) ->
            case silico_npu_ids:is_google_edgetpu_node_name(Cand) orelse lists:member(Cand, ClassEntries) of
                true -> Cand;
                false -> pick_primary_edgetpu_class_entry(ClassEntries)
            end;
        undefined ->
            pick_primary_edgetpu_class_entry(ClassEntries)
    end.

pick_primary_edgetpu_class_entry(ClassEntries) ->
    case [E || E <- ClassEntries, E =/= "edgetpu-soc"] of
        [First | _] -> First;
        [] -> hd(ClassEntries)
    end.

edgetpu_dev_link_matches(Path, InstName, ClassEntries) ->
    case file:read_link_info(Path, [raw]) of
        {ok, #file_info{type = symlink}} ->
            case read_link_basename(Path) of
                undefined ->
                    false;
                TargetBase ->
                    TargetBase =:= InstName orelse
                        lists:member(TargetBase, ClassEntries) orelse
                        TargetBase =:= "edgetpu-soc"
            end;
        {ok, _} ->
            true;
        {error, _} ->
            false
    end.

resolve_edgetpu_dev_info(ClassRoot, DevRoot, InstName, ClassEntries) ->
    EdgetpuPath = DevRoot ++ "/edgetpu",
    FoundDev =
        case edgetpu_dev_link_matches(EdgetpuPath, InstName, ClassEntries) of
            true ->
                {found, EdgetpuPath};
            false ->
                ChipCands =
                    case is_safe_dev_token(InstName) of
                        true -> [DevRoot ++ "/" ++ InstName];
                        false -> []
                    end,
                NonSocCands = [
                    DevRoot ++ "/" ++ E
                    || E <- ClassEntries, E =/= "edgetpu-soc", E =/= InstName, is_safe_dev_token(E)
                ],
                SocCands =
                    case ClassEntries =:= [] orelse lists:member("edgetpu-soc", ClassEntries) of
                        true -> [DevRoot ++ "/edgetpu-soc"];
                        false -> []
                    end,
                find_first_existing_dev_node(ChipCands ++ NonSocCands ++ SocCands)
        end,
    DevNode =
        case FoundDev of
            {found, P} ->
                P;
            none ->
                case is_safe_dev_token(InstName) of
                    true -> DevRoot ++ "/" ++ InstName;
                    false -> EdgetpuPath
                end
        end,
    PrimaryClassDir =
        case {ClassRoot, ClassEntries} of
            {none, _} ->
                undefined;
            {_, []} ->
                undefined;
            {CRoot, _} ->
                ChosenEntry = pick_edgetpu_class_entry_for_dev(DevNode, InstName, ClassEntries),
                CRoot ++ "/" ++ ChosenEntry
        end,
    {DevNode, PrimaryClassDir}.

find_first_existing_dev_node([]) ->
    none;
find_first_existing_dev_node([Path | Rest]) ->
    case file:read_link_info(Path, [raw]) of
        {ok, _} -> {found, Path};
        {error, _} -> find_first_existing_dev_node(Rest)
    end.

pick_edgetpu_class_entry_for_dev(DevNode, InstName, ClassEntries) ->
    LinkBase =
        case file:read_link_info(DevNode, [raw]) of
            {ok, #file_info{type = symlink}} -> read_link_basename(DevNode);
            _ -> filename:basename(DevNode)
        end,
    case LinkBase =/= undefined andalso lists:member(LinkBase, ClassEntries) of
        true ->
            LinkBase;
        false ->
            case lists:member(InstName, ClassEntries) of
                true -> InstName;
                false -> pick_primary_edgetpu_class_entry(ClassEntries)
            end
    end.

read_edgetpu_attr(PhysDir, PrimaryClassDir, AttrName, MaxBytes) ->
    case read_trimmed_capped(PhysDir ++ "/" ++ AttrName, MaxBytes) of
        undefined ->
            case PrimaryClassDir of
                undefined -> undefined;
                CDir -> read_trimmed_capped(CDir ++ "/" ++ AttrName, MaxBytes)
            end;
        Val ->
            Val
    end.

-spec read_matching_edgetpu_compatible(string()) -> binary() | undefined.
read_matching_edgetpu_compatible(DevDir) ->
    case prim_file:read_file(DevDir ++ "/of_node/compatible") of
        {ok, Bin} when byte_size(Bin) > 0 ->
            Parts = binary:split(Bin, <<0>>, [global]),
            find_first_edgetpu_compatible(Parts);
        {ok, <<>>} ->
            undefined;
        {error, _} ->
            read_uevent_matching_edgetpu_compatible(DevDir)
    end.

find_first_edgetpu_compatible([]) ->
    undefined;
find_first_edgetpu_compatible([<<>> | Rest]) ->
    find_first_edgetpu_compatible(Rest);
find_first_edgetpu_compatible([Entry | Rest]) ->
    case silico_npu_ids:is_google_edgetpu_compatible(Entry) of
        true -> Entry;
        false -> find_first_edgetpu_compatible(Rest)
    end.

read_uevent_matching_edgetpu_compatible(Dir) ->
    case prim_file:read_file(Dir ++ "/uevent") of
        {ok, Bin} ->
            Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global, trim_all]),
            find_matching_edgetpu_of_compatible_line(Lines);
        _ ->
            undefined
    end.

find_matching_edgetpu_of_compatible_line([]) ->
    undefined;
find_matching_edgetpu_of_compatible_line([<<"OF_COMPATIBLE_", Rest/binary>> | Tail]) ->
    case parse_of_compat_val(Rest) of
        {ok, Val} ->
            case silico_npu_ids:is_google_edgetpu_compatible(Val) of
                true -> Val;
                false -> find_matching_edgetpu_of_compatible_line(Tail)
            end;
        error ->
            find_matching_edgetpu_of_compatible_line(Tail)
    end;
find_matching_edgetpu_of_compatible_line([_ | Tail]) ->
    find_matching_edgetpu_of_compatible_line(Tail).

is_google_edgetpu_platform_node(PDir, Entry) ->
    NodeName = resolve_nvdla_name(PDir, Entry),
    case silico_npu_ids:is_google_edgetpu_node_name(NodeName) of
        false ->
            false;
        true ->
            Compat =
                case read_dt_compatible(PDir) of
                    undefined -> read_uevent_field(PDir, <<"OF_COMPATIBLE_0=">>);
                    C -> C
                end,
            case Compat of
                undefined -> true;
                <<"google,", _/binary>> -> true;
                _ -> false
            end
    end.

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

-spec read_pci_info(string()) -> {map(), non_neg_integer() | undefined}.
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
    case read_u64_dec(Path) of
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
            case parse_u64_dec_str(Base) of
                N when is_integer(N) -> [N];
                undefined -> []
            end
    end.

read_devfreq(PhysDir) ->
    DfRoot = PhysDir ++ "/devfreq",
    case list_dir_entries(DfRoot) of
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
                                case parse_pos_u64_dec_str(Tok) of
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

-spec read_dev_major_minor(string()) -> {non_neg_integer(), non_neg_integer()} | undefined.
read_dev_major_minor(DevPath) ->
    case read_trimmed_capped(DevPath, ?MAX_NUMERIC_FILE_BYTES) of
        undefined ->
            undefined;
        Bin ->
            case binary:split(Bin, <<":">>, [global]) of
                [MajB, MinB] ->
                    case {parse_u32_dec_str(binary_to_list(MajB)), parse_u32_dec_str(binary_to_list(MinB))} of
                        {Maj, Min} when is_integer(Maj), is_integer(Min) -> {Maj, Min};
                        _ -> undefined
                    end;
                _ ->
                    undefined
            end
    end.

add_dev_major_minor(ClassDir, Details) ->
    case read_dev_major_minor(ClassDir ++ "/dev") of
        {Maj, Min} ->
            Details#{<<"linux.dev_major">> => Maj, <<"linux.dev_minor">> => Min};
        undefined ->
            Details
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
        {ok, Entries} -> lists:sort([E || E <- Entries, E =/= "", hd(E) =/= $.]);
        _ -> []
    end.

-spec list_dir_entries_checked(string(), binary()) -> {[string()], [binary()], boolean()}.
list_dir_entries_checked(Dir, Label) ->
    case prim_file:list_dir(Dir) of
        {ok, Entries} ->
            {lists:sort([E || E <- Entries, E =/= "", hd(E) =/= $.]), [], true};
        {error, enoent} ->
            {[], [], true};
        {error, enotdir} ->
            {[], [], true};
        {error, _Reason} ->
            {[], [<<"sysfs_dir_unreadable:", Label/binary>>], false}
    end.

list_dir_fold(Dir, Label, Fun) ->
    list_dir_fold_complete(Dir, Label, fun(Entry, {DAcc, WAcc, CAcc}) ->
        {D1, W1} = Fun(Entry, {DAcc, WAcc}),
        {D1, W1, CAcc}
    end).

list_dir_fold_complete(Dir, Label, Fun) ->
    case list_dir_entries_checked(Dir, Label) of
        {Entries, [], true} ->
            {DevsRev, WarningsRev, Complete} = lists:foldl(Fun, {[], [], true}, Entries),
            {lists:reverse(DevsRev), lists:reverse(WarningsRev), Complete};
        {_, Warnings, Complete} ->
            {[], Warnings, Complete}
    end.

read_trimmed(Path) ->
    case prim_file:read_file(Path) of
        {ok, Bin} -> trim_and_reject_nul(Bin);
        _ -> undefined
    end.

read_trimmed_capped(Path, MaxBytes) ->
    case prim_file:read_file(Path) of
        {ok, Bin} when byte_size(Bin) =< MaxBytes -> trim_and_reject_nul(Bin);
        _ -> undefined
    end.

trim_and_reject_nul(Bin) ->
    case trim_ascii_bytes(Bin) of
        <<>> ->
            undefined;
        Trimmed ->
            case binary:match(Trimmed, <<0>>) of
                nomatch -> Trimmed;
                _ -> undefined
            end
    end.

trim_ascii_bytes(Bin) ->
    B1 = trim_ascii_leading(Bin),
    trim_ascii_trailing(B1, byte_size(B1)).

trim_ascii_leading(<<C, Rest/binary>>)
  when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n; C =:= 0 ->
    trim_ascii_leading(Rest);
trim_ascii_leading(Bin) ->
    Bin.

trim_ascii_trailing(_Bin, 0) ->
    <<>>;
trim_ascii_trailing(Bin, Len) ->
    C = binary:at(Bin, Len - 1),
    case C =:= $\s orelse C =:= $\t orelse C =:= $\r orelse C =:= $\n orelse C =:= 0 of
        true -> trim_ascii_trailing(Bin, Len - 1);
        false -> binary:part(Bin, 0, Len)
    end.

read_hex_u16(Path) ->
    case read_hex_u32(Path) of
        N when is_integer(N) -> N band 16#ffff;
        _ -> undefined
    end.

read_hex_u32(Path) ->
    case read_trimmed_capped(Path, ?MAX_NUMERIC_FILE_BYTES) of
        undefined ->
            undefined;
        Bin ->
            S0 = binary_to_list(Bin),
            S =
                case S0 of
                    [$0, C | Rest] when C =:= $x; C =:= $X -> Rest;
                    _ -> S0
                end,
            case all_hex_digits(S) of
                true ->
                    try list_to_integer(S, 16) of
                        N when N >= 0, N =< ?MAX_U64 -> N;
                        _ -> undefined
                    catch
                        _:_ -> undefined
                    end;
                false ->
                    undefined
            end
    end.

read_u64_dec(Path) ->
    case read_trimmed_capped(Path, ?MAX_NUMERIC_FILE_BYTES) of
        undefined -> undefined;
        Bin -> parse_u64_dec_str(binary_to_list(Bin))
    end.

read_dec_int(Path) ->
    case read_trimmed_capped(Path, ?MAX_NUMERIC_FILE_BYTES) of
        undefined -> undefined;
        Bin -> parse_i64_str(binary_to_list(Bin))
    end.

read_pos_dec_int(Path) ->
    case read_u64_dec(Path) of
        N when is_integer(N), N > 0 -> N;
        _ -> undefined
    end.

parse_u64_dec_str(Str) ->
    case all_digits(Str) of
        true ->
            try list_to_integer(Str) of
                N when N >= 0, N =< ?MAX_U64 -> N;
                _ -> undefined
            catch
                _:_ -> undefined
            end;
        false ->
            undefined
    end.

parse_pos_u64_dec_str(Str) ->
    case parse_u64_dec_str(Str) of
        N when is_integer(N), N > 0 -> N;
        _ -> undefined
    end.

parse_u32_dec_str(Str) ->
    case parse_u64_dec_str(Str) of
        N when is_integer(N), N =< ?MAX_U32 -> N;
        _ -> undefined
    end.

parse_i64_str("-" ++ Rest = Str) ->
    case all_digits(Rest) of
        true -> parse_i64_bounds(Str);
        false -> undefined
    end;
parse_i64_str(Str) ->
    case all_digits(Str) of
        true -> parse_i64_bounds(Str);
        false -> undefined
    end.

parse_i64_bounds(Str) ->
    try list_to_integer(Str) of
        N when N >= -16#8000000000000000, N =< 16#7fffffffffffffff -> N;
        _ -> undefined
    catch
        _:_ -> undefined
    end.

all_digits([_ | _] = S) ->
    lists:all(fun(C) -> C >= $0 andalso C =< $9 end, S);
all_digits(_) ->
    false.

all_hex_digits([_ | _] = S) ->
    lists:all(
        fun(C) ->
            (C >= $0 andalso C =< $9) orelse
                (C >= $a andalso C =< $f) orelse
                (C >= $A andalso C =< $F)
        end,
        S
    );
all_hex_digits(_) ->
    false.

maybe_put(Map, _K, undefined) -> Map;
maybe_put(Map, K, V) -> Map#{K => V}.

maybe_put_bin(Map, _K, undefined) -> Map;
maybe_put_bin(Map, _K, <<>>) -> Map;
maybe_put_bin(Map, K, V) when is_binary(V) -> Map#{K => V}.
