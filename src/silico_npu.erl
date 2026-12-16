-module(silico_npu).

-export([
    probe/0,
    probe/1,
    devices/0,
    devices/1,
    capabilities/0,
    capabilities/1,
    format_devices/0,
    format_devices/1,
    nif_loaded/0,
    normalize_raw/2
]).

-type method_opt() :: auto | nif | pure_erlang.
-type opts() :: #{method => method_opt()}.

-spec nif_loaded() -> boolean().
nif_loaded() ->
    (not silico_npu_nif:nif_disabled()) andalso silico_npu_nif:is_loaded().

%% Always probes live without caching because USB/PCIe NPUs can hotplug,
%% re-enumerate after firmware loading, or change permissions and clocks at runtime.
-spec probe() -> {ok, map()} | {error, term()}.
probe() ->
    probe(#{}).

-spec probe(opts()) -> {ok, map()} | {error, term()}.
probe(Opts) when is_map(Opts) ->
    case validate_opts(Opts) of
        {ok, Method} -> do_probe(Method);
        {error, _} = Err -> Err
    end.

-spec normalize_raw(map(), nif | pure_erlang) -> map().
normalize_raw(Raw, Method) ->
    silico_npu_normalize:normalize(Raw, Method).

-spec devices() -> {ok, [map()]} | {error, term()}.
devices() ->
    devices(#{}).

-spec devices(map()) -> {ok, [map()]} | {error, term()}.
devices(#{vsn := _, probe := _, host := _, devices := Devs}) ->
    {ok, Devs};
devices(Opts) when is_map(Opts) ->
    case probe(Opts) of
        {ok, #{devices := Devs}} -> {ok, Devs};
        Err -> Err
    end.

-spec capabilities() -> {ok, map()} | {error, term()}.
capabilities() ->
    capabilities(#{}).

-spec capabilities(map()) -> {ok, map()} | {error, term()}.
capabilities(#{vsn := _, probe := _, host := _, devices := _} = Snap) ->
    {ok, silico_npu_normalize:capabilities(Snap)};
capabilities(Opts) when is_map(Opts) ->
    case probe(Opts) of
        {ok, Snap} -> {ok, silico_npu_normalize:capabilities(Snap)};
        Err -> Err
    end.

-spec format_devices() -> {ok, binary()} | {error, term()}.
format_devices() ->
    format_devices(#{}).

-spec format_devices(map()) -> {ok, binary()} | {error, term()}.
format_devices(#{vsn := _, probe := _, host := _, devices := _} = Snap) ->
    {ok, silico_npu_normalize:format_devices(Snap)};
format_devices(Opts) when is_map(Opts) ->
    case probe(Opts) of
        {ok, Snap} -> {ok, silico_npu_normalize:format_devices(Snap)};
        Err -> Err
    end.

%% ---------------- Option Validation & Live Dispatch ----------------

validate_opts(Opts) ->
    Unknown = lists:sort([K || K <- maps:keys(Opts), K =/= method]),
    case Unknown of
        [_ | _] ->
            {error, {unknown_options, Unknown}};
        [] ->
            Method = maps:get(method, Opts, auto),
            case validate_method(Method) of
                ok -> {ok, Method};
                Err -> Err
            end
    end.

validate_method(auto) -> ok;
validate_method(nif) -> ok;
validate_method(pure_erlang) -> ok;
validate_method(Other) -> {error, {invalid_method, Other}}.

do_probe(auto) ->
    case silico_npu_nif:nif_disabled() of
        true ->
            probe_pure_erlang();
        false ->
            case silico_npu_nif:probe_raw() of
                {ok, Raw} ->
                    {ok, silico_npu_normalize:normalize(Raw, nif)};
                {error, unsupported_os} ->
                    {error, unsupported_os};
                {error, _} ->
                    probe_pure_erlang()
            end
    end;
do_probe(nif) ->
    case silico_npu_nif:nif_disabled() of
        true ->
            {error, nif_not_loaded};
        false ->
            case silico_npu_nif:probe_raw() of
                {ok, Raw} -> {ok, silico_npu_normalize:normalize(Raw, nif)};
                {error, Reason} -> {error, Reason}
            end
    end;
do_probe(pure_erlang) ->
    probe_pure_erlang().

probe_pure_erlang() ->
    case silico_npu_normalize:detect_host() of
        #{os := linux} ->
            case silico_npu_linux_pure:probe_raw() of
                {ok, Raw} -> {ok, silico_npu_normalize:normalize(Raw, pure_erlang)};
                {error, Reason} -> {error, Reason}
            end;
        #{os := macos} ->
            case silico_npu_darwin_pure:probe_raw() of
                {ok, Raw} -> {ok, silico_npu_normalize:normalize(Raw, pure_erlang)};
                {error, Reason} -> {error, Reason}
            end;
        _ ->
            {error, unsupported_os}
    end.
