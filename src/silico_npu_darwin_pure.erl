-module(silico_npu_darwin_pure).

-export([
    probe_raw/0,
    parse_ioreg_ane/2,
    parse_ioreg_ane/3,
    parse_ioreg_ane_parents/1,
    parse_ioreg_usb/1,
    parse_ioreg_pci/1,
    parse_ioreg_pmgr_ane_freq/1,
    extract_le_data_prop/3
]).

-define(IOREG_PATH, "/usr/sbin/ioreg").
-define(UNAME_PATH, "/usr/bin/uname").
-define(CMD_TIMEOUT_MS, 2500).

-spec probe_raw() -> {ok, map()} | {error, term()}.
probe_raw() ->
    case os:type() of
        {unix, darwin} ->
            case filelib:is_file(?IOREG_PATH) of
                false ->
                    {error, ioreg_unavailable};
                true ->
                    Host = silico_npu_normalize:detect_host(),
                    KernelRel = read_uname_release(),
                    {AneDevs, W1, C1} =
                        case run_cmd(?IOREG_PATH, ["-t", "-r", "-c", "H11ANEIn", "-d", "1", "-w", "0"]) of
                            {ok, Bin1} ->
                                case split_ioreg_blocks(Bin1, <<"H11ANEIn">>) of
                                    [] ->
                                        {[], [], true};
                                    _ ->
                                        PmgrFreq =
                                            case run_cmd(?IOREG_PATH, ["-r", "-n", "pmgr", "-d", "1", "-l", "-w", "0"]) of
                                                {ok, PmgrBin} -> parse_ioreg_pmgr_ane_freq(PmgrBin);
                                                _ -> undefined
                                            end,
                                        {ParentMap, Wp, Cp} = fetch_ane_parents(Bin1),
                                        {parse_ioreg_ane(Bin1, PmgrFreq, ParentMap), Wp, Cp}
                                end;
                            {error, _} ->
                                {[], [<<"ioreg_ane_probe_failed">>], false}
                        end,
                    {UsbDevs, W2, C2} =
                        case run_cmd(?IOREG_PATH, ["-t", "-r", "-c", "IOUSBHostDevice", "-d", "1", "-w", "0"]) of
                            {ok, Bin2} -> {parse_ioreg_usb(Bin2), [], true};
                            {error, _} -> {[], [<<"ioreg_usb_probe_failed">>], false}
                        end,
                    {PciDevs, W3, C3} =
                        case run_cmd(?IOREG_PATH, ["-t", "-r", "-c", "IOPCIDevice", "-d", "1", "-w", "0"]) of
                            {ok, Bin3} -> {parse_ioreg_pci(Bin3), [], true};
                            {error, _} -> {[], [<<"ioreg_pci_probe_failed">>], false}
                        end,
                    Base = #{
                        os => maps:get(os, Host),
                        arch => maps:get(arch, Host),
                        complete => C1 andalso C2 andalso C3,
                        warnings => W1 ++ W2 ++ W3,
                        raw_devices => AneDevs ++ UsbDevs ++ PciDevs
                    },
                    {ok, maybe_put(Base, kernel_release, KernelRel)}
            end;
        _ ->
            {error, unsupported_os}
    end.

fetch_ane_parents(AneTreeBin) ->
    Blocks = split_ioreg_blocks(AneTreeBin, <<"H11ANEIn">>),
    BareNames = lists:usort(lists:filtermap(
        fun(#{parent := {ParentSeg, _}}) ->
                case strip_at_location(ParentSeg) of
                    <<>> -> false;
                    Bare -> {true, binary_to_list(Bare)}
                end;
           (_) ->
                false
        end,
        Blocks
    )),
    lists:foldl(
        fun(BareName, {MapAcc, WAcc, CAcc}) ->
            case run_cmd(?IOREG_PATH, ["-r", "-n", BareName, "-d", "1", "-w", "0"]) of
                {ok, PBin} ->
                    Parsed = parse_ioreg_ane_parents(PBin),
                    {maps:merge(MapAcc, Parsed), WAcc, CAcc};
                {error, _} ->
                    {MapAcc, [<<"ioreg_ane_parent_probe_failed">> | WAcc], false}
            end
        end,
        {#{}, [], true},
        BareNames
    ).

%% ---------------- Monitored Isolated Port Execution ----------------

read_uname_release() ->
    case filelib:is_file(?UNAME_PATH) of
        true ->
            case run_cmd(?UNAME_PATH, ["-r"]) of
                {ok, Bin} ->
                    case string:trim(binary_to_list(Bin)) of
                        "" -> undefined;
                        S -> list_to_binary(S)
                    end;
                _ ->
                    undefined
            end;
        false ->
            undefined
    end.

run_cmd(Exec, Args) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, MonRef} = spawn_monitor(fun() ->
        Parent ! {Ref, exec_cmd(Exec, Args)}
    end),
    receive
        {Ref, Result} ->
            demonitor(MonRef, [flush]),
            Result;
        {'DOWN', MonRef, process, Pid, Reason} ->
            {error, {worker_exit, Reason}}
    after ?CMD_TIMEOUT_MS + 500 ->
        exit(Pid, kill),
        receive {'DOWN', MonRef, process, Pid, _} -> ok end,
        receive {Ref, _} -> ok after 0 -> ok end,
        {error, cmd_timeout}
    end.

exec_cmd(Exec, Args) ->
    try
        Port = erlang:open_port(
            {spawn_executable, Exec},
            [{args, Args}, binary, exit_status, hide, use_stdio]
        ),
        collect_port(Port, [])
    catch
        _:Reason ->
            {error, {spawn_failed, Reason}}
    end.

collect_port(Port, Acc) ->
    receive
        {Port, {data, Chunk}} ->
            collect_port(Port, [Chunk | Acc]);
        {Port, {exit_status, 0}} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {Port, {exit_status, Status}} ->
            {error, {exit_status, Status}}
    after ?CMD_TIMEOUT_MS ->
        try erlang:port_close(Port) catch _:_ -> ok end,
        {error, cmd_timeout}
    end.

%% ---------------- Pure Text ioreg Parsers (Zero XML / xmerl Deps) ----------------

-spec parse_ioreg_ane_parents(binary()) -> map().
parse_ioreg_ane_parents(Bin) when is_binary(Bin) ->
    Blocks = split_ioreg_blocks(Bin, any),
    lists:foldl(
        fun(#{entry_name := EntryName, reg_id := RegId, props := PropsBin}, Acc) ->
            Info0 = #{},
            Info1 = maybe_put(Info0, name, extract_data_string_prop(PropsBin, <<"name">>)),
            Info2 = maybe_put(Info1, compatible, extract_data_string_prop(PropsBin, <<"compatible">>)),
            Acc1 =
                case RegId of
                    undefined -> Acc;
                    _ -> Acc#{{reg_id, RegId} => Info2}
                end,
            case EntryName of
                <<>> -> Acc1;
                _ -> Acc1#{{seg, EntryName} => Info2}
            end
        end,
        #{},
        Blocks
    ).

-spec parse_ioreg_ane(binary(), {pos_integer(), pos_integer(), binary()} | undefined) -> [map()].
parse_ioreg_ane(Bin, PmgrFreq) when is_binary(Bin) ->
    parse_ioreg_ane(Bin, PmgrFreq, #{}).

-spec parse_ioreg_ane(binary(), {pos_integer(), pos_integer(), binary()} | undefined, map()) -> [map()].
parse_ioreg_ane(Bin, PmgrFreq, ParentMap) when is_binary(Bin), is_map(ParentMap) ->
    Blocks = split_ioreg_blocks(Bin, <<"H11ANEIn">>),
    lists:map(
        fun(#{entry_name := EntryName, id := ServicePath, parent := ParentInfo, props := PropsBin}) ->
            Drv = extract_quoted_prop(PropsBin, <<"CFBundleIdentifier">>),
            MatchName = extract_quoted_prop(PropsBin, <<"IONameMatched">>),
            FwState =
                case extract_bool_prop(PropsBin, <<"FirmwareLoaded">>) of
                    true -> ready;
                    false -> needs_firmware;
                    undefined -> unknown
                end,
            Cores = extract_dict_int(PropsBin, <<"ANEDevicePropertyNumANECores">>),
            Arch = extract_dict_str(PropsBin, <<"ANEDevicePropertyTypeANEArchitectureTypeStr">>),
            AneVer = extract_dict_int(PropsBin, <<"ANEDevicePropertyANEVersion">>),
            AneMin = extract_dict_int(PropsBin, <<"ANEDevicePropertyANEMinorVersion">>),
            HwBoard = extract_dict_int(PropsBin, <<"ANEDevicePropertyANEHWBoardType">>),
            HwSub = extract_dict_int(PropsBin, <<"ANEDevicePropertyANEHWBoardSubType">>),
            Bonded = extract_dict_int(PropsBin, <<"ANEDevicePropertyBondedModeSupported">>),

            ParentProps = lookup_parent_props(ParentInfo, ParentMap),
            ParentPropName = maps:get(name, ParentProps, undefined),
            ParentCompat = maps:get(compatible, ParentProps, undefined),
            ParentBareName =
                case ParentInfo of
                    {ParentSeg, _} ->
                        case strip_at_location(ParentSeg) of
                            <<>> -> undefined;
                            B -> B
                        end;
                    _ ->
                        undefined
                end,

            Details0 = #{<<"iokit.class">> => <<"H11ANEIn">>},
            Details1 = maybe_put(Details0, <<"dt.compatible">>, ParentCompat),
            Details2 = maybe_put(Details1, <<"iokit.name_matched">>, MatchName),
            Details3 = maybe_put(Details2, <<"iokit.ane_version">>, AneVer),
            Details4 = maybe_put(Details3, <<"iokit.ane_minor_version">>, AneMin),
            Details5 = maybe_put(Details4, <<"iokit.hw_board_type">>, HwBoard),
            Details6 = maybe_put(Details5, <<"iokit.hw_board_subtype">>, HwSub),
            Details7 =
                case Bonded of
                    undefined -> Details6;
                    0 -> Details6#{<<"iokit.bonded_mode_supported">> => false};
                    _ -> Details6#{<<"iokit.bonded_mode_supported">> => true}
                end,
            {MinK, MaxK, Details8} =
                case PmgrFreq of
                    {Min, Max, Src} -> {Min, Max, Details7#{<<"pmgr.freq_source">> => Src}};
                    undefined -> {undefined, undefined, Details7}
                end,
            Name = pick_first_nonempty([ParentPropName, ParentBareName, EntryName, <<"ane">>]),
            Dev0 = #{
                name => Name,
                bus => soc,
                phase => 1,
                state => FwState,
                details => Details8
            },
            Dev1 = maybe_put(Dev0, id, ServicePath),
            Dev2 = maybe_put(Dev1, driver, Drv),
            Dev3 = maybe_put(Dev2, cores, Cores),
            Dev4 = maybe_put(Dev3, architecture, Arch),
            Dev5 = maybe_put(Dev4, min_freq_khz, MinK),
            maybe_put(Dev5, max_freq_khz, MaxK)
        end,
        Blocks
    ).

lookup_parent_props({ParentSeg, ParentRegId}, ParentMap) ->
    case ParentRegId =/= undefined andalso maps:is_key({reg_id, ParentRegId}, ParentMap) of
        true ->
            maps:get({reg_id, ParentRegId}, ParentMap);
        false ->
            maps:get({seg, ParentSeg}, ParentMap, #{})
    end;
lookup_parent_props(_, _ParentMap) ->
    #{}.

-spec parse_ioreg_usb(binary()) -> [map()].
parse_ioreg_usb(Bin) when is_binary(Bin) ->
    Blocks = split_ioreg_blocks(Bin, <<"IOUSBHostDevice">>),
    lists:filtermap(
        fun(#{entry_name := EntryName, id := ServicePath, props := PropsBin}) ->
            Vid = extract_int_prop(PropsBin, <<"idVendor">>),
            Pid = extract_int_prop(PropsBin, <<"idProduct">>),
            case is_integer(Vid) andalso is_integer(Pid) andalso is_known_npu_usb(Vid, Pid) of
                false ->
                    false;
                true ->
                    Usb0 = #{vendor_id => Vid, product_id => Pid},
                    Usb1 = maybe_put(Usb0, bcd_device, extract_int_prop(PropsBin, <<"bcdDevice">>)),
                    Usb2 = maybe_put(Usb1, bcd_usb, extract_int_prop(PropsBin, <<"bcdUSB">>)),
                    Addr =
                        case extract_int_prop(PropsBin, <<"USB Address">>) of
                            undefined -> extract_int_prop(PropsBin, <<"kUSBAddress">>);
                            A -> A
                        end,
                    Usb3 = maybe_put(Usb2, device_address, Addr),
                    LocId =
                        case extract_int_prop(PropsBin, <<"locationID">>) of
                            L when is_integer(L) -> L band 16#ffffffff;
                            _ -> undefined
                        end,
                    Usb4 = maybe_put(Usb3, location_id, LocId),
                    Speed =
                        case extract_int_prop(PropsBin, <<"UsbLinkSpeed">>) of
                            S when is_integer(S), S > 0 -> S;
                            _ -> undefined
                        end,
                    Usb5 = maybe_put(Usb4, speed_bps, Speed),
                    VendorStr =
                        case extract_quoted_prop(PropsBin, <<"USB Vendor Name">>) of
                            undefined -> extract_quoted_prop(PropsBin, <<"kUSBVendorString">>);
                            VS -> VS
                        end,
                    ProductStr =
                        case extract_quoted_prop(PropsBin, <<"USB Product Name">>) of
                            undefined -> extract_quoted_prop(PropsBin, <<"kUSBProductString">>);
                            PS -> PS
                        end,
                    Details0 = #{<<"iokit.class">> => <<"IOUSBHostDevice">>},
                    Details1 = maybe_put(Details0, <<"usb.vendor_string">>, VendorStr),
                    Details2 = maybe_put(Details1, <<"usb.product_string">>, ProductStr),
                    Name = pick_first_nonempty([EntryName, <<"IOUSBHostDevice">>]),
                    Dev0 = #{
                        name => Name,
                        bus => usb,
                        phase => 2,
                        usb => Usb5,
                        details => Details2
                    },
                    {true, maybe_put(Dev0, id, ServicePath)}
            end
        end,
        Blocks
    ).

-spec parse_ioreg_pci(binary()) -> [map()].
parse_ioreg_pci(Bin) when is_binary(Bin) ->
    Blocks = split_ioreg_blocks(Bin, <<"IOPCIDevice">>),
    lists:filtermap(
        fun(#{entry_name := EntryName, id := ServicePath, props := PropsBin}) ->
            Vid = extract_le_data_prop(PropsBin, <<"vendor-id">>, 2),
            Did = extract_le_data_prop(PropsBin, <<"device-id">>, 2),
            Sdid = extract_le_data_prop(PropsBin, <<"subsystem-id">>, 2),
            PClass = extract_le_data_prop(PropsBin, <<"class-code">>, 3),
            IsBridge = is_integer(PClass) andalso ((PClass bsr 16) band 16#ff) =:= 16#06,
            case (not IsBridge) andalso is_integer(Vid) andalso is_integer(Did) andalso is_known_npu_pci(Vid, Did, Sdid) of
                false ->
                    false;
                true ->
                    Pci0 = #{vendor_id => Vid, device_id => Did},
                    Pci1 = maybe_put(Pci0, subsystem_vendor_id, extract_le_data_prop(PropsBin, <<"subsystem-vendor-id">>, 2)),
                    Pci2 = maybe_put(Pci1, subsystem_device_id, Sdid),
                    Pci3 = maybe_put(Pci2, revision, extract_le_data_prop(PropsBin, <<"revision-id">>, 1)),
                    Pci4 = maybe_put(Pci3, pci_class, PClass),
                    Name = pick_first_nonempty([strip_at_location(EntryName), <<"IOPCIDevice">>]),
                    Dev0 = #{
                        name => Name,
                        bus => pci,
                        phase => 2,
                        pci => Pci4,
                        details => #{<<"iokit.class">> => <<"IOPCIDevice">>}
                    },
                    {true, maybe_put(Dev0, id, ServicePath)}
            end
        end,
        Blocks
    ).

-spec parse_ioreg_pmgr_ane_freq(binary()) -> {pos_integer(), pos_integer(), binary()} | undefined.
parse_ioreg_pmgr_ane_freq(Bin) when is_binary(Bin) ->
    case extract_raw_data_bytes(Bin, <<"perf-domains">>) of
        undefined ->
            undefined;
        PdBytes ->
            try_ane_vs_indices(Bin, find_ane_vs_indices(PdBytes))
    end.

find_ane_vs_indices(Bytes) when byte_size(Bytes) >= 28 ->
    <<VsIdx:8, _:88, NameBytes:16/binary, Rest/binary>> = Bytes,
    Name = hd(binary:split(NameBytes, <<0>>)),
    case Name of
        <<"ANE", _/binary>> -> [VsIdx | find_ane_vs_indices(Rest)];
        _ -> find_ane_vs_indices(Rest)
    end;
find_ane_vs_indices(_) ->
    [].

try_ane_vs_indices(_Bin, []) ->
    undefined;
try_ane_vs_indices(Bin, [VsIdx | Rest]) ->
    IdxBin = integer_to_binary(VsIdx),
    Candidates = [
        <<"voltage-states", IdxBin/binary>>,
        <<"voltage-states", IdxBin/binary, "-sram">>
    ],
    case try_voltage_state_keys(Bin, Candidates) of
        undefined -> try_ane_vs_indices(Bin, Rest);
        Found -> Found
    end.

try_voltage_state_keys(_Bin, []) ->
    undefined;
try_voltage_state_keys(Bin, [Key | Rest]) ->
    case extract_raw_data_bytes(Bin, Key) of
        undefined ->
            try_voltage_state_keys(Bin, Rest);
        Bytes ->
            case parse_voltage_table_bytes(Bytes) of
                {ok, MinK, MaxK} -> {MinK, MaxK, Key};
                error -> try_voltage_state_keys(Bin, Rest)
            end
    end.

parse_voltage_table_bytes(Bytes) when byte_size(Bytes) >= 8, byte_size(Bytes) =< 4096, (byte_size(Bytes) rem 8) =:= 0 ->
    RawVals = [Val || <<Val:32/unsigned-little, _Mv:32/unsigned-little>> <= Bytes, Val > 1],
    case RawVals of
        [] ->
            error;
        [First | _] ->
            IsMono = is_monotonic(RawVals),
            AllHz = lists:all(fun(V) -> V >= 50000000 end, RawVals),
            AllKhz = lists:all(fun(V) -> V >= 50000 andalso V =< 20000000 end, RawVals),
            Last = lists:last(RawVals),
            case {IsMono, AllHz, AllKhz} of
                {true, true, _} -> {ok, First div 1000, Last div 1000};
                {true, false, true} -> {ok, First, Last};
                _ -> error
            end
    end;
parse_voltage_table_bytes(_) ->
    error.

is_monotonic([_]) -> true;
is_monotonic([A, B | Rest]) when A =< B -> is_monotonic([B | Rest]);
is_monotonic(_) -> false.

%% ---------------- ioreg Tree & Property Scanning Helpers ----------------

split_ioreg_blocks(Bin, ClassFilter) ->
    Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global]),
    collect_blocks(Lines, ClassFilter, [], none, []).

collect_blocks([], _ClassFilter, _Ancestors, Active, Acc) ->
    lists:reverse(flush_active(Active, Acc));
collect_blocks([Line | Rest], ClassFilter, Ancestors, Active, Acc) ->
    case match_tree_entry_line(Line) of
        {ok, Pos, EntryName, RegId} ->
            Acc2 = flush_active(Active, Acc),
            Anc1 = pop_ancestors(Ancestors, Pos),
            Anc2 = [{Pos, EntryName, RegId} | Anc1],
            case matches_class_filter(Line, ClassFilter) of
                true ->
                    NextActive = #{
                        entry_name => EntryName,
                        reg_id => RegId,
                        id => build_ioservice_path(Anc2),
                        parent => extract_parent_info(Anc2),
                        props_lines => [],
                        seen_brace => false
                    },
                    collect_blocks(Rest, ClassFilter, Anc2, NextActive, Acc2);
                false ->
                    collect_blocks(Rest, ClassFilter, Anc2, none, Acc2)
            end;
        nomatch ->
            case Active of
                none ->
                    collect_blocks(Rest, ClassFilter, Ancestors, none, Acc);
                #{seen_brace := true, props_lines := PL} ->
                    collect_blocks(Rest, ClassFilter, Ancestors, Active#{props_lines => [<<"\n">>, Line | PL]}, Acc);
                #{seen_brace := false} ->
                    case is_open_brace_line(Line) of
                        true ->
                            collect_blocks(Rest, ClassFilter, Ancestors, Active#{seen_brace => true, props_lines => [Line]}, Acc);
                        false ->
                            collect_blocks(Rest, ClassFilter, Ancestors, Active, Acc)
                    end
            end
    end.

flush_active(#{seen_brace := true, props_lines := PL} = Active, Acc) ->
    PropsBin = iolist_to_binary(lists:reverse(PL)),
    Block = #{
        entry_name => maps:get(entry_name, Active),
        reg_id => maps:get(reg_id, Active),
        id => maps:get(id, Active),
        parent => maps:get(parent, Active),
        props => PropsBin
    },
    [Block | Acc];
flush_active(_, Acc) ->
    Acc.

match_tree_entry_line(Line) ->
    case binary:match(Line, <<"+-o ">>) of
        {Pos, 4} ->
            case is_tree_prefix(Line, Pos) of
                true ->
                    EntryName = extract_entry_name(Line, Pos + 4),
                    RegId = extract_reg_id(Line),
                    {ok, Pos, EntryName, RegId};
                false ->
                    nomatch
            end;
        nomatch ->
            nomatch
    end.

is_tree_prefix(_Line, 0) ->
    true;
is_tree_prefix(Line, Pos) ->
    Prefix = binary:part(Line, 0, Pos),
    is_tree_prefix_bytes(Prefix).

is_tree_prefix_bytes(<<>>) -> true;
is_tree_prefix_bytes(<<$ , Rest/binary>>) -> is_tree_prefix_bytes(Rest);
is_tree_prefix_bytes(<<$|, Rest/binary>>) -> is_tree_prefix_bytes(Rest);
is_tree_prefix_bytes(_) -> false.

is_open_brace_line(Line) ->
    Trimmed = strip_tree_and_spaces(Line),
    case Trimmed of
        <<"{", _/binary>> -> true;
        _ -> false
    end.

strip_tree_and_spaces(<<$ , Rest/binary>>) -> strip_tree_and_spaces(Rest);
strip_tree_and_spaces(<<$|, Rest/binary>>) -> strip_tree_and_spaces(Rest);
strip_tree_and_spaces(<<$\t, Rest/binary>>) -> strip_tree_and_spaces(Rest);
strip_tree_and_spaces(Bin) -> Bin.

matches_class_filter(_Line, any) ->
    true;
matches_class_filter(Line, ClassName) when is_binary(ClassName) ->
    Needle = <<"<class ", ClassName/binary, ",">>,
    binary:match(Line, Needle) =/= nomatch.

pop_ancestors([{D, _, _} | Rest], Pos) when D >= Pos ->
    pop_ancestors(Rest, Pos);
pop_ancestors(Ancestors, _Pos) ->
    Ancestors.

build_ioservice_path(Ancestors) ->
    case lists:reverse(Ancestors) of
        [{0, <<"Root">>, _}, {_, _HostNode, _} | Rest] when Rest =/= [] ->
            Segs = [Name || {_, Name, _} <- Rest, byte_size(Name) > 0],
            case Segs of
                [] -> undefined;
                _ -> iolist_to_binary([<<"IOService:/">>, lists:join(<<"/">>, Segs)])
            end;
        _ ->
            undefined
    end.

extract_parent_info([_Self, {_, ParentSeg, ParentRegId} | _]) when ParentSeg =/= <<"Root">>, byte_size(ParentSeg) > 0 ->
    {ParentSeg, ParentRegId};
extract_parent_info(_) ->
    undefined.

extract_entry_name(Line, Start) ->
    Sub = binary:part(Line, Start, byte_size(Line) - Start),
    case binary:split(Sub, <<"  <">>) of
        [Name | _] -> list_to_binary(string:trim(binary_to_list(Name)));
        _ -> <<>>
    end.

extract_reg_id(Line) ->
    case binary:match(Line, <<", id 0x">>) of
        {Pos, 7} ->
            Rest = binary:part(Line, Pos + 7, byte_size(Line) - Pos - 7),
            Hex = take_hex_prefix(Rest, []),
            case Hex of
                [] -> undefined;
                _ -> list_to_binary("0x" ++ lists:reverse(Hex))
            end;
        nomatch ->
            undefined
    end.

take_hex_prefix(<<C:8, Rest/binary>>, Acc)
  when (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F) ->
    take_hex_prefix(Rest, [C | Acc]);
take_hex_prefix(_, Acc) ->
    Acc.

strip_at_location(Bin) when is_binary(Bin) ->
    case binary:split(Bin, <<"@">>) of
        [Bare | _] -> Bare;
        _ -> Bin
    end.

pick_first_nonempty([]) -> <<"unknown">>;
pick_first_nonempty([B | _]) when is_binary(B), byte_size(B) > 0 -> B;
pick_first_nonempty([_ | Rest]) -> pick_first_nonempty(Rest).

extract_quoted_prop(Bin, Key) ->
    Needle = <<"\"", Key/binary, "\" = \"">>,
    case binary:match(Bin, Needle) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - Pos - Len),
            case binary:split(Rest, <<"\"">>) of
                [Val | _] when byte_size(Val) > 0 -> Val;
                _ -> undefined
            end;
        nomatch ->
            undefined
    end.

extract_bool_prop(Bin, Key) ->
    Needle = <<"\"", Key/binary, "\" = ">>,
    case binary:match(Bin, Needle) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - Pos - Len),
            case Rest of
                <<"Yes", _/binary>> -> true;
                <<"No", _/binary>> -> false;
                _ -> undefined
            end;
        nomatch ->
            undefined
    end.

extract_int_prop(Bin, Key) ->
    Needle = <<"\"", Key/binary, "\" = ">>,
    case binary:match(Bin, Needle) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - Pos - Len),
            take_leading_int(Rest);
        nomatch ->
            undefined
    end.

extract_dict_int(Bin, Key) ->
    Needle = <<"\"", Key/binary, "\"=">>,
    case binary:match(Bin, Needle) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - Pos - Len),
            take_leading_int(Rest);
        nomatch ->
            undefined
    end.

extract_dict_str(Bin, Key) ->
    Needle = <<"\"", Key/binary, "\"=\"">>,
    case binary:match(Bin, Needle) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - Pos - Len),
            case binary:split(Rest, <<"\"">>) of
                [Val | _] when byte_size(Val) > 0 -> Val;
                _ -> undefined
            end;
        nomatch ->
            undefined
    end.

%% Decode ioreg CFData properties in BOTH hex (<601e0000>) and ASCII-quoted
%% (<"d(">, <">d">, <"M">, <"str1","str2">) representations.
extract_ioreg_data_prop(Bin, Key) ->
    Needle = <<"\"", Key/binary, "\" = <">>,
    case binary:match(Bin, Needle) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - Pos - Len),
            LineRest = take_until_eol(Rest),
            Trimmed = trim_trailing_ws(LineRest),
            case byte_size(Trimmed) > 0 andalso binary:last(Trimmed) =:= $> of
                false ->
                    undefined;
                true ->
                    Inner = binary:part(Trimmed, 0, byte_size(Trimmed) - 1),
                    decode_ioreg_data_inner(Inner)
            end;
        nomatch ->
            undefined
    end.

decode_ioreg_data_inner(<<>>) ->
    {hex, <<>>};
decode_ioreg_data_inner(Inner) ->
    Size = byte_size(Inner),
    case Size >= 2 andalso binary:first(Inner) =:= $" andalso binary:last(Inner) =:= $" of
        true ->
            Body = binary:part(Inner, 1, Size - 2),
            Parts = binary:split(Body, <<"\",\"">>, [global]),
            {ascii, iolist_to_binary(lists:join(<<0>>, Parts))};
        false ->
            case decode_hex(Inner) of
                undefined -> undefined;
                Bytes -> {hex, Bytes}
            end
    end.

extract_raw_data_bytes(Bin, Key) ->
    case extract_ioreg_data_prop(Bin, Key) of
        {_, Bytes} when byte_size(Bytes) > 0 -> Bytes;
        _ -> undefined
    end.

extract_data_string_prop(Bin, Key) ->
    case extract_ioreg_data_prop(Bin, Key) of
        {_, Bytes} when byte_size(Bytes) > 0 ->
            case binary:split(Bytes, <<0>>) of
                [First | _] when byte_size(First) > 0 -> First;
                _ -> undefined
            end;
        _ ->
            extract_quoted_prop(Bin, Key)
    end.

-spec extract_le_data_prop(binary(), binary(), pos_integer()) -> non_neg_integer() | undefined.
extract_le_data_prop(Bin, Key, NumBytes) when is_binary(Bin), is_binary(Key), is_integer(NumBytes), NumBytes > 0 ->
    case extract_ioreg_data_prop(Bin, Key) of
        {hex, Bytes} when byte_size(Bytes) >= NumBytes ->
            <<Slice:NumBytes/binary, _/binary>> = Bytes,
            le_bytes_to_int(Slice, 0, 0);
        {ascii, Bytes} when byte_size(Bytes) > 0 ->
            %% ioreg suppresses trailing NUL bytes when rendering CFData in ASCII mode.
            Padded =
                case byte_size(Bytes) of
                    Len when Len >= NumBytes -> Bytes;
                    Len -> <<Bytes/binary, 0:((NumBytes - Len) * 8)>>
                end,
            <<Slice:NumBytes/binary, _/binary>> = Padded,
            le_bytes_to_int(Slice, 0, 0);
        _ ->
            undefined
    end.

take_until_eol(Bin) ->
    case binary:split(Bin, [<<"\r\n">>, <<"\n">>, <<"\r">>]) of
        [Line | _] -> Line;
        _ -> Bin
    end.

trim_trailing_ws(Bin) ->
    Size = byte_size(Bin),
    trim_trailing_ws(Bin, Size).

trim_trailing_ws(_Bin, 0) ->
    <<>>;
trim_trailing_ws(Bin, N) ->
    case binary:at(Bin, N - 1) of
        C when C =:= $ ; C =:= $\t -> trim_trailing_ws(Bin, N - 1);
        _ -> binary:part(Bin, 0, N)
    end.

le_bytes_to_int(<<>>, _Shift, Acc) -> Acc;
le_bytes_to_int(<<B:8, Rest/binary>>, Shift, Acc) ->
    le_bytes_to_int(Rest, Shift + 8, Acc bor (B bsl Shift)).

decode_hex(Bin) ->
    Cleaned = [C || <<C:8>> <= Bin, is_hex_char(C)],
    case length(Cleaned) rem 2 of
        0 when Cleaned =/= [] -> hex_pairs_to_bin(Cleaned, <<>>);
        _ -> undefined
    end.

hex_pairs_to_bin([], Acc) -> Acc;
hex_pairs_to_bin([H, L | Rest], Acc) ->
    B = (hex_val(H) bsl 4) bor hex_val(L),
    hex_pairs_to_bin(Rest, <<Acc/binary, B:8>>).

is_hex_char(C) ->
    (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F).

hex_val(C) when C >= $0, C =< $9 -> C - $0;
hex_val(C) when C >= $a, C =< $f -> 10 + (C - $a);
hex_val(C) when C >= $A, C =< $F -> 10 + (C - $A).

take_leading_int(Bin) ->
    Digits = take_digits(Bin, []),
    case Digits of
        [] -> undefined;
        _ ->
            try list_to_integer(lists:reverse(Digits)) of
                N when N >= 0 -> N;
                _ -> undefined
            catch
                _:_ -> undefined
            end
    end.

take_digits(<<C:8, Rest/binary>>, Acc) when C >= $0, C =< $9 ->
    take_digits(Rest, [C | Acc]);
take_digits(_, Acc) ->
    Acc.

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

maybe_put(Map, _K, undefined) -> Map;
maybe_put(Map, K, V) -> Map#{K => V}.
