-module(octo_runtime@foreign).

-export([
    newWriter/0,
    finishWriter/1,
    writeU8/2,
    writeI32/2,
    writeF64/2,
    writeBool/2,
    writeString/2,
    writeBytes/2,
    writeArrayBufferRaw/2,
    newReader/1,
    readU8/1,
    readI32/1,
    readF64/1,
    readBool/1,
    readString/1,
    readBytes/1,
    readArrayBufferRaw/1,
    readerEnterDepth/1,
    readerLeaveDepth/1,
    bytesFromUtf8/1,
    bytesToUtf8/1,
    bytesFromHex/1,
    bytesToHex/1,
    bytesLength/1,
    bytesConcat/2,
    shmWriteImpl/1,
    shmReadImpl/1,
    shmUnlinkImpl/1,
    getHttpContextImpl/0,
    setBrowserAuthTokenImpl/1,
    bindClientUserImpl/1,
    joinClientTopicImpl/1,
    leaveClientTopicImpl/1,
    browserPushImpl/5,
    registerBrowserPushImpl/2,
    subscribeChannelImpl/2,
    unsubscribeChannelImpl/1,
    replyOk/2,
    replyErr/2,
    sendStreamChunk/2,
    sendStreamEnd/1,
    callUdsImpl/6,
    callForgetUdsImpl/6,
    callStreamUdsImpl/7,
    serveUdsImpl/1,
    servePublicHttpImpl/1,
    dispatchEmbeddedImpl/3,
    dispatchEmbeddedStreamImpl/4,
    registerShutdownHook/1,
    newParLatch/1,
    countDownParLatch/1,
    parRunTwo/2,
    isCancelledImpl/0,
    pushTimeoutMs/1,
    popTimeoutMs/1,
    getTimeoutMs/0,
    runWithTimeoutMs/2,
    pushAutoShmForTarget/1,
    popAutoShm/1
]).

-export([init/1, handle_event/2, handle_call/2, handle_info/2, terminate/2, code_change/3]).
-purs_ignore_exports([init/1, handle_event/2, handle_call/2, handle_info/2, terminate/2, code_change/3]).

%% -------------------------------------------------------------------
%% Binary Writer / Reader (process-local mutable handle via ref)
%% -------------------------------------------------------------------

newWriter() ->
    fun() ->
        Ref = make_ref(),
        erlang:put({octo_w, Ref}, []),
        Ref
    end.

finishWriter(Ref) ->
    fun() ->
        Chunks = case erlang:get({octo_w, Ref}) of
            undefined -> [];
            L -> L
        end,
        iolist_to_binary(lists:reverse(Chunks))
    end.

append_writer(Ref, Bin) ->
    Chunks = case erlang:get({octo_w, Ref}) of
        undefined -> [];
        L -> L
    end,
    erlang:put({octo_w, Ref}, [Bin | Chunks]),
    unit.

writeU8(Ref, V) ->
    fun() -> append_writer(Ref, <<(V band 16#ff):8>>) end.

writeI32(Ref, V) ->
    fun() -> append_writer(Ref, <<V:32/little-signed>>) end.

writeF64(Ref, {octo_ieee754_raw, Bin}) when is_binary(Bin), byte_size(Bin) =:= 8 ->
    fun() -> append_writer(Ref, Bin) end;
writeF64(Ref, V) ->
    fun() -> append_writer(Ref, <<V:64/little-float>>) end.

writeBool(Ref, V) ->
    fun() ->
        B = case V of true -> <<1>>; false -> <<0>> end,
        append_writer(Ref, B)
    end.

writeString(Ref, S) ->
    fun() ->
        Bin = ensure_binary(S),
        append_writer(Ref, <<(byte_size(Bin)):32/little-signed, Bin/binary>>)
    end.

writeBytes(Ref, B) ->
    fun() ->
        Bin = ensure_binary(B),
        Thresh = auto_shm_threshold(),
        case Thresh > 0 andalso byte_size(Bin) >= Thresh andalso is_auto_shm_allowed() of
            true ->
                case write_auto_shm_file(Bin) of
                    {ok, PathBin} when byte_size(PathBin) > 0, byte_size(PathBin) =< 4096 ->
                        Hdr = 16#80000000 bor byte_size(PathBin),
                        PrevAb = case erlang:get(octo_last_auto_shm_bytes) of
                            undefined -> 0;
                            N -> N
                        end,
                        erlang:put(octo_last_auto_shm_bytes, PrevAb + byte_size(Bin)),
                        append_writer(Ref, <<Hdr:32/little-unsigned, PathBin/binary, (byte_size(Bin)):32/little-unsigned>>);
                    _ ->
                        append_writer(Ref, <<(byte_size(Bin)):32/little-signed, Bin/binary>>)
                end;
            false ->
                append_writer(Ref, <<(byte_size(Bin)):32/little-signed, Bin/binary>>)
        end
    end.

writeArrayBufferRaw(Ref, AB) ->
    writeBytes(Ref, AB).

newReader(Bin) ->
    fun() ->
        Ref = make_ref(),
        B = ensure_binary(Bin),
        erlang:put({octo_r, Ref}, {B, 0, 0}),
        Ref
    end.

reader_take(_Ref, N) when N < 0 ->
    erlang:error(iolist_to_binary(io_lib:format("octopurs wire negative length: ~p", [N])));
reader_take(Ref, N) ->
    case erlang:get({octo_r, Ref}) of
        {Bin, Pos, Depth} when Pos + N =< byte_size(Bin) ->
            Slice = binary:part(Bin, Pos, N),
            erlang:put({octo_r, Ref}, {Bin, Pos + N, Depth}),
            Slice;
        {Bin, Pos, _Depth} ->
            erlang:error(iolist_to_binary(
                io_lib:format("octopurs wire EOF: need ~p bytes at ~p/~p", [N, Pos, byte_size(Bin)])
            ));
        undefined ->
            erlang:error(<<"octopurs invalid reader handle">>)
    end.

readU8(Ref) ->
    fun() ->
        <<V:8>> = reader_take(Ref, 1),
        V
    end.

readI32(Ref) ->
    fun() ->
        <<V:32/little-signed>> = reader_take(Ref, 4),
        V
    end.

readF64(Ref) ->
    fun() ->
        Slice = reader_take(Ref, 8),
        try
            <<V:64/little-float>> = Slice,
            V
        catch
            error:{badmatch, _} ->
                {octo_ieee754_raw, Slice}
        end
    end.

readBool(Ref) ->
    fun() ->
        <<V:8>> = reader_take(Ref, 1),
        V =/= 0
    end.

readString(Ref) ->
    fun() ->
        <<N:32/little-signed>> = reader_take(Ref, 4),
        if
            N < 0 ->
                erlang:error(iolist_to_binary(io_lib:format("octopurs negative string length: ~p", [N])));
            true ->
                reader_take(Ref, N)
        end
    end.

readBytes(Ref) ->
    fun() ->
        <<Hdr:32/little-unsigned>> = reader_take(Ref, 4),
        case (Hdr band 16#80000000) =/= 0 of
            true ->
                PLen = Hdr band 16#7fffffff,
                if
                    PLen =< 0 orelse PLen > 4096 ->
                        erlang:error(iolist_to_binary(io_lib:format("octopurs invalid auto-SHM path length: ~p", [PLen])));
                    true ->
                        PathBin = reader_take(Ref, PLen),
                        <<ByteLen:32/little-unsigned>> = reader_take(Ref, 4),
                        read_and_unlink_auto_shm_file(PathBin, ByteLen)
                end;
            false ->
                <<N:32/little-signed>> = <<Hdr:32/little-unsigned>>,
                if
                    N < 0 ->
                        erlang:error(iolist_to_binary(io_lib:format("octopurs negative bytes length: ~p", [N])));
                    true ->
                        reader_take(Ref, N)
                end
        end
    end.

readArrayBufferRaw(Ref) ->
    readBytes(Ref).

readerEnterDepth(Ref) ->
    fun() ->
        case erlang:get({octo_r, Ref}) of
            {Bin, Pos, Depth} ->
                D1 = Depth + 1,
                if
                    D1 > 64 ->
                        erlang:error(<<"octopurs wire max recursion depth exceeded (64)">>);
                    true ->
                        erlang:put({octo_r, Ref}, {Bin, Pos, D1}),
                        unit
                end;
            undefined ->
                erlang:error(<<"octopurs invalid reader handle">>)
        end
    end.

readerLeaveDepth(Ref) ->
    fun() ->
        case erlang:get({octo_r, Ref}) of
            {Bin, Pos, Depth} when Depth > 0 ->
                erlang:put({octo_r, Ref}, {Bin, Pos, Depth - 1}),
                unit;
            _ ->
                unit
        end
    end.

%% -------------------------------------------------------------------
%% Bytes helpers (Octo.Bytes = Uint8Array = native Erlang binary())
%% -------------------------------------------------------------------

ensure_binary(B) when is_binary(B) -> B;
ensure_binary(L) when is_list(L) -> iolist_to_binary(L).

bytesFromUtf8(S) -> ensure_binary(S).

bytesToUtf8(B) -> ensure_binary(B).

bytesLength(B) -> byte_size(ensure_binary(B)).

bytesConcat(A, B) ->
    BA = ensure_binary(A),
    BB = ensure_binary(B),
    <<BA/binary, BB/binary>>.

bytesFromHex(S) ->
    Trimmed = string:trim(ensure_binary(S)),
    decode_hex(Trimmed, <<>>).

decode_hex(<<Hi:8, Lo:8, Rest/binary>>, Acc) ->
    B = (hex_nibble(Hi) bsl 4) bor hex_nibble(Lo),
    decode_hex(Rest, <<Acc/binary, B:8>>);
decode_hex(_, Acc) ->
    Acc.

hex_nibble(C) when C >= $0, C =< $9 -> C - $0;
hex_nibble(C) when C >= $a, C =< $f -> C - $a + 10;
hex_nibble(C) when C >= $A, C =< $F -> C - $A + 10;
hex_nibble(_) -> 0.

bytesToHex(B) ->
    Bin = ensure_binary(B),
    << <<(hex_char(X bsr 4)):8, (hex_char(X band 16#0f)):8>> || <<X:8>> <= Bin >>.

hex_char(N) when N < 10 -> $0 + N;
hex_char(N) -> $a + (N - 10).

%% -------------------------------------------------------------------
%% Octo.Shm file-backed shared buffer helpers
%% -------------------------------------------------------------------

octo_shm_dir() ->
    Dir = case os:getenv("OCTO_RUN_DIR") of
        false -> "/tmp/octopurs";
        "" -> "/tmp/octopurs";
        D -> D
    end,
    _ = filelib:ensure_dir(filename:join(Dir, "x")),
    Dir.

shmWriteImpl(Bytes) ->
    fun() ->
        Bin = ensure_binary(Bytes),
        Seq = next_seq(),
        PathStr = filename:join(
            octo_shm_dir(),
            lists:flatten(io_lib:format("shm-erl-~s-~p.bin", [os:getpid(), Seq]))
        ),
        ok = file:write_file(PathStr, Bin),
        #{path => list_to_binary(PathStr), byteLen => byte_size(Bin)}
    end.

shmReadImpl(#{path := PathBin, byteLen := ByteLen}) ->
    fun() ->
        if
            ByteLen =< 0 -> <<>>;
            true ->
                case file:read_file(binary_to_list(PathBin)) of
                    {ok, Bin} -> Bin;
                    {error, Reason} ->
                        erlang:error(iolist_to_binary(
                            io_lib:format("octopurs shmRead ~s: ~p", [PathBin, Reason])
                        ))
                end
        end
    end.

shmUnlinkImpl(#{path := PathBin}) ->
    fun() ->
        case PathBin of
            <<>> -> unit;
            _ ->
                _ = file:delete(binary_to_list(PathBin)),
                unit
        end
    end.

auto_shm_threshold() ->
    case persistent_term:get({octo_runtime, auto_shm_thresh}, undefined) of
        undefined ->
            T = case os:getenv("OCTO_SHM_AUTO_BYTES") of
                false -> 65536;
                "" -> 65536;
                S ->
                    case string:to_integer(string:trim(S)) of
                        {N, ""} when N > 0 -> N;
                        {N, ""} when N =< 0 -> 0;
                        _ -> 65536
                    end
            end,
            persistent_term:put({octo_runtime, auto_shm_thresh}, T),
            T;
        T ->
            T
    end.

auto_shm_run_dir_set() ->
    case os:getenv("OCTO_RUN_DIR") of
        false -> false;
        "" -> false;
        _ -> true
    end.

default_auto_shm() ->
    case persistent_term:get({octo_runtime, default_auto_shm}, undefined) of
        undefined ->
            Val = auto_shm_threshold() > 0 andalso auto_shm_run_dir_set(),
            persistent_term:put({octo_runtime, default_auto_shm}, Val),
            Val;
        Val ->
            Val
    end.

is_auto_shm_allowed() ->
    case auto_shm_threshold() > 0 andalso auto_shm_run_dir_set() of
        false -> false;
        true ->
            case erlang:get(octo_auto_shm) of
                undefined -> default_auto_shm();
                V -> V
            end
    end.

target_is_local_unix(TargetBin) ->
    case TargetBin of
        <<>> -> false;
        _ ->
            Upper = string:uppercase(binary_to_list(TargetBin)),
            case parse_octo_addr("OCTO_ADDR_" ++ Upper, "OCTO_SOCK_" ++ Upper) of
                {ok, {unix, _}} -> true;
                _ -> false
            end
    end.

pushAutoShmForTarget(Target) ->
    fun() ->
        case auto_shm_threshold() > 0 andalso auto_shm_run_dir_set() of
            false -> false;
            true ->
                Prev = is_auto_shm_allowed(),
                Want = target_is_local_unix(ensure_binary(Target)),
                Def = default_auto_shm(),
                case Want =:= Def of
                    true -> erlang:erase(octo_auto_shm);
                    false -> erlang:put(octo_auto_shm, Want)
                end,
                Prev
        end
    end.

popAutoShm(Prev) ->
    fun() ->
        case auto_shm_threshold() > 0 andalso auto_shm_run_dir_set() of
            false -> unit;
            true ->
                Def = default_auto_shm(),
                case Prev =:= Def of
                    true -> erlang:erase(octo_auto_shm);
                    false -> erlang:put(octo_auto_shm, Prev)
                end,
                unit
        end
    end.

is_valid_auto_shm_path(PathStr) ->
    case string:find(PathStr, "..") of
        nomatch ->
            Dir = string:trim(octo_shm_dir(), trailing, "/"),
            Parent = string:trim(filename:dirname(PathStr), trailing, "/"),
            Base = filename:basename(PathStr),
            Parent =:= Dir andalso lists:prefix("octo-abuf-", Base) andalso lists:suffix(".shm", Base);
        _ ->
            false
    end.

write_auto_shm_file(Bin) ->
    Seq = next_seq(),
    PathStr = filename:join(
        octo_shm_dir(),
        lists:flatten(io_lib:format("octo-abuf-erl-~s-~p.shm", [os:getpid(), Seq]))
    ),
    case file:write_file(PathStr, Bin) of
        ok -> {ok, list_to_binary(PathStr)};
        {error, _} -> error
    end.

read_and_unlink_auto_shm_file(PathBin, ByteLen) ->
    PathStr = binary_to_list(PathBin),
    case is_valid_auto_shm_path(PathStr) of
        false ->
            erlang:error(iolist_to_binary(io_lib:format("octopurs wire invalid auto-SHM path: ~s", [PathBin])));
        true ->
            try
                case ByteLen of
                    0 -> <<>>;
                    _ ->
                        case file:read_file(PathStr) of
                            {ok, Bin} when byte_size(Bin) =:= ByteLen -> Bin;
                            {ok, Bin} ->
                                erlang:error(iolist_to_binary(io_lib:format("octopurs auto-SHM size mismatch ~s: got ~p want ~p", [PathBin, byte_size(Bin), ByteLen])));
                            {error, Reason} ->
                                erlang:error(iolist_to_binary(io_lib:format("octopurs auto-SHM read ~s: ~p", [PathBin, Reason])))
                        end
                end
            after
                _ = file:delete(PathStr)
            end
    end.

%% -------------------------------------------------------------------
%% HttpContext, Push Relay, Shutdown Hooks, Concurrency & Timeouts
%% -------------------------------------------------------------------

getHttpContextImpl() ->
    fun() ->
        case erlang:get(octo_http_ctx) of
            undefined ->
                #{
                    method => <<>>,
                    path => <<>>,
                    authBearer => <<>>,
                    sessionCookie => <<>>,
                    userAgent => <<>>,
                    remoteAddr => <<>>,
                    traceId => <<>>,
                    traceparent => <<>>,
                    tracestate => <<>>,
                    clientId => <<>>
                };
            Ctx ->
                Ctx
        end
    end.

is_lower_hex_bin(<<>>) -> true;
is_lower_hex_bin(<<C:8, Rest/binary>>) when (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) ->
    is_lower_hex_bin(Rest);
is_lower_hex_bin(_) -> false.

is_all_zero_bin(<<>>) -> true;
is_all_zero_bin(<<$0:8, Rest/binary>>) -> is_all_zero_bin(Rest);
is_all_zero_bin(_) -> false.

parse_w3c_traceparent(Raw) ->
    Bin = string:lowercase(string:trim(ensure_binary(Raw))),
    case binary:split(Bin, <<"-">>, [global]) of
        [Ver, Tid, Pid, Fl] ->
            Ok = byte_size(Ver) =:= 2 andalso Ver =/= <<"ff">> andalso is_lower_hex_bin(Ver)
                andalso byte_size(Tid) =:= 32 andalso is_lower_hex_bin(Tid) andalso (not is_all_zero_bin(Tid))
                andalso byte_size(Pid) =:= 16 andalso is_lower_hex_bin(Pid) andalso (not is_all_zero_bin(Pid))
                andalso byte_size(Fl) =:= 2 andalso is_lower_hex_bin(Fl),
            case Ok of
                true -> {ok, Ver, Tid, Pid, Fl};
                false -> error
            end;
        _ ->
            error
    end.

random_hex_bytes(N) ->
    B0 = crypto:strong_rand_bytes(N),
    B = case B0 =:= binary:copy(<<0>>, N) of
        true -> <<(binary:copy(<<0>>, N - 1))/binary, 1:8>>;
        false -> B0
    end,
    bytesToHex(B).

make_outgoing_trace_payload(BaseFlags, PL) ->
    {Tp0, Ts0} = case erlang:get(octo_http_ctx) of
        #{traceparent := T, tracestate := S} -> {ensure_binary(T), ensure_binary(S)};
        _ ->
            EnvTp = case os:getenv("OCTO_TRACEPARENT") of false -> <<>>; V -> list_to_binary(string:trim(V)) end,
            EnvTs = case os:getenv("OCTO_TRACESTATE") of false -> <<>>; V2 -> list_to_binary(string:trim(V2)) end,
            {EnvTp, EnvTs}
    end,
    case parse_w3c_traceparent(Tp0) of
        {ok, _Ver, Tid, _OldPid, Fl} ->
            ChildSpan = random_hex_bytes(8),
            ChildTp = <<"00-", Tid/binary, "-", ChildSpan/binary, "-", Fl/binary>>,
            Ts = case byte_size(Ts0) > 4096 of
                true -> binary:part(Ts0, 0, 4096);
                false -> Ts0
            end,
            Wrapped = <<(byte_size(ChildTp)):16/little-unsigned, ChildTp/binary, (byte_size(Ts)):16/little-unsigned, Ts/binary, PL/binary>>,
            {BaseFlags bor 16#40, Wrapped, ChildSpan};
        error ->
            {BaseFlags, PL, <<>>}
    end.

unpack_incoming_trace_payload(Flags, Payload) ->
    case (Flags band 16#40) =/= 0 of
        false ->
            {Flags, Payload, undefined};
        true ->
            BaseFlags = Flags band (bnot 16#40),
            case Payload of
                <<TpLen:16/little-unsigned, Rest1/binary>> when byte_size(Rest1) >= TpLen + 2 ->
                    <<Tp:TpLen/binary, TsLen:16/little-unsigned, Rest2/binary>> = Rest1,
                    case byte_size(Rest2) >= TsLen of
                        true ->
                            <<Ts:TsLen/binary, Body/binary>> = Rest2,
                            Tid = case parse_w3c_traceparent(Tp) of
                                {ok, _, T, _, _} -> T;
                                error -> <<>>
                            end,
                            Ctx = #{
                                method => <<>>,
                                path => <<>>,
                                authBearer => <<>>,
                                sessionCookie => <<>>,
                                userAgent => <<>>,
                                remoteAddr => <<>>,
                                traceId => Tid,
                                traceparent => Tp,
                                tracestate => Ts,
                                clientId => <<>>
                            },
                            {BaseFlags, Body, Ctx};
                        false ->
                            {BaseFlags, Payload, undefined}
                    end;
                _ ->
                    {BaseFlags, Payload, undefined}
            end
    end.

emit_rpc_metric(TargetBin, OpId, StatusStr, Ms) ->
    case persistent_term:get({octo_runtime, metrics_udp}, undefined) of
        none ->
            ok;
        undefined ->
            Val = case os:getenv("OCTO_METRICS_UDP") of
                false -> none;
                "" -> none;
                Raw ->
                    case parse_tcp_addr(string:trim(Raw)) of
                        {ok, {tcp, HostStr, Port}} ->
                            case inet:parse_address(HostStr) of
                                {ok, Ip} ->
                                    case gen_udp:open(0, [binary]) of
                                        {ok, Sock} -> {Sock, Ip, Port};
                                        _ -> none
                                    end;
                                _ -> none
                            end;
                        _ -> none
                    end
            end,
            persistent_term:put({octo_runtime, metrics_udp}, Val),
            case Val of
                none -> ok;
                _ -> emit_rpc_metric(TargetBin, OpId, StatusStr, Ms)
            end;
        {Sock, Ip, Port} ->
            Self = case os:getenv("OCTO_SELF") of
                false -> "erlang";
                "" -> "erlang";
                S -> S
            end,
            Line = iolist_to_binary(io_lib:format("~s ~s ~p ~s ~.4f~n", [Self, TargetBin, OpId, StatusStr, Ms])),
            _ = gen_udp:send(Sock, Ip, Port, Line),
            ok
    end.

setBrowserAuthTokenImpl(_Tok) -> fun() -> unit end.
bindClientUserImpl(_Uid) -> fun() -> unit end.
joinClientTopicImpl(_Topic) -> fun() -> unit end.
leaveClientTopicImpl(_Topic) -> fun() -> unit end.
registerBrowserPushImpl(_PushId, _Handler) -> fun() -> unit end.
subscribeChannelImpl(_Chan, _Handler) -> fun() -> 0 end.
unsubscribeChannelImpl(_SubId) -> fun() -> unit end.

browserPushImpl(AudKind, AudKey, FrameKind, RouteKey, Payload) ->
    fun() ->
        case parse_octo_addr("OCTO_PUSH_ADDR", "") of
            {ok, Addr} ->
                case connect_addr(Addr, 5000) of
                    {ok, Sock} ->
                        AK = ensure_binary(AudKey),
                        RK = ensure_binary(RouteKey),
                        PL = ensure_binary(Payload),
                        Pkt = <<
                            (AudKind band 16#ff):8,
                            (byte_size(AK)):16/little-unsigned, AK/binary,
                            (FrameKind band 16#ff):8,
                            (byte_size(RK)):16/little-unsigned, RK/binary,
                            (byte_size(PL)):32/little-unsigned, PL/binary
                        >>,
                        _ = gen_tcp:send(Sock, Pkt),
                        _ = gen_tcp:close(Sock),
                        unit;
                    {error, _} ->
                        unit
                end;
            {error, _} ->
                unit
        end
    end.

registerShutdownHook(Hook) ->
    fun() ->
        Owner = ensure_owner(),
        Owner ! {add_hook, Hook},
        unit
    end.

run_shutdown_hooks() ->
    Owner = ensure_owner(),
    Ref = make_ref(),
    Owner ! {take_hooks, self(), Ref},
    Hooks = receive
        {hooks, Ref, Hs} -> Hs
    after 2000 ->
        []
    end,
    lists:foreach(
        fun(H) ->
            try H() catch _:_ -> ok end
        end,
        Hooks
    ).

newParLatch(N) ->
    fun() ->
        Ref = atomics:new(1, [{signed, true}]),
        atomics:put(Ref, 1, N),
        Ref
    end.

countDownParLatch(Ref) ->
    fun() ->
        atomics:sub_get(Ref, 1, 1) =:= 0
    end.

parRunTwo(A, B) ->
    fun() ->
        ParentCtx = erlang:get(octo_http_ctx),
        ParentCancel = erlang:get(octo_cancel_flag),
        ParentTimeout = erlang:get(octo_timeout_ms),
        RunChild = fun(Fn) ->
            case ParentCtx of undefined -> ok; _ -> erlang:put(octo_http_ctx, ParentCtx) end,
            case ParentCancel of undefined -> ok; _ -> erlang:put(octo_cancel_flag, ParentCancel) end,
            case ParentTimeout of undefined -> ok; _ -> erlang:put(octo_timeout_ms, ParentTimeout) end,
            Fn()
        end,
        {_P1, M1} = spawn_monitor(fun() -> RunChild(A) end),
        {_P2, M2} = spawn_monitor(fun() -> RunChild(B) end),
        wait_down(M1),
        wait_down(M2),
        unit
    end.

wait_down(MRef) ->
    receive
        {'DOWN', MRef, process, _, _} -> ok
    end.

isCancelledImpl() ->
    fun() ->
        case erlang:get(octo_cancel_flag) of
            undefined -> false;
            Ref -> atomics:get(Ref, 1) =/= 0
        end
    end.

pushTimeoutMs(Ms) ->
    fun() ->
        Prev = case erlang:get(octo_timeout_ms) of
            undefined -> 0;
            P -> P
        end,
        erlang:put(octo_timeout_ms, Ms),
        Prev
    end.

popTimeoutMs(Prev) ->
    fun() ->
        if
            Prev =< 0 -> erlang:erase(octo_timeout_ms);
            true -> erlang:put(octo_timeout_ms, Prev)
        end,
        unit
    end.

getTimeoutMs() ->
    fun() ->
        case erlang:get(octo_timeout_ms) of
            undefined -> 0;
            P -> P
        end
    end.

runWithTimeoutMs(Ms, Action) ->
    fun() ->
        Prev = (pushTimeoutMs(Ms))(),
        try
            Action()
        after
            (popTimeoutMs(Prev))()
        end,
        unit
    end.

%% -------------------------------------------------------------------
%% Persistent Owner Process (Socket Pool, Seq Counter, Shutdown Hooks)
%% -------------------------------------------------------------------

ensure_owner() ->
    case whereis(octo_runtime_owner) of
        undefined ->
            Pid = spawn(fun() -> owner_loop(#{pool => #{}, hooks => [], seq => 1}) end),
            try register(octo_runtime_owner, Pid) of
                true -> Pid
            catch
                error:badarg ->
                    Pid ! stop,
                    ensure_owner()
            end;
        Pid ->
            Pid
    end.

owner_loop(State = #{pool := Pool, hooks := Hooks, seq := Seq}) ->
    receive
        stop ->
            ok;
        {next_seq, From, Ref} ->
            From ! {seq, Ref, Seq},
            owner_loop(State#{seq := Seq + 1});
        {add_hook, Hook} ->
            owner_loop(State#{hooks := [Hook | Hooks]});
        {take_hooks, From, Ref} ->
            From ! {hooks, Ref, Hooks},
            owner_loop(State#{hooks := []});
        {borrow_sock, Target, Caller, Ref} ->
            case maps:get(Target, Pool, []) of
                [Sock | Rest] ->
                    case gen_tcp:controlling_process(Sock, Caller) of
                        ok ->
                            Caller ! {sock, Ref, {ok, Sock}},
                            owner_loop(State#{pool := Pool#{Target => Rest}});
                        {error, _} ->
                            _ = gen_tcp:close(Sock),
                            Caller ! {sock, Ref, none},
                            owner_loop(State#{pool := Pool#{Target => Rest}})
                    end;
                [] ->
                    Caller ! {sock, Ref, none},
                    owner_loop(State)
            end;
        {return_sock, Target, Sock} ->
            List = maps:get(Target, Pool, []),
            case length(List) < 16 of
                true ->
                    owner_loop(State#{pool := Pool#{Target => [Sock | List]}});
                false ->
                    _ = gen_tcp:close(Sock),
                    owner_loop(State)
            end;
        {invalidate_pool, Target} ->
            Old = maps:get(Target, Pool, []),
            lists:foreach(fun(S) -> _ = gen_tcp:close(S) end, Old),
            owner_loop(State#{pool := maps:remove(Target, Pool)})
    end.

next_seq() ->
    Owner = ensure_owner(),
    Ref = make_ref(),
    Owner ! {next_seq, self(), Ref},
    receive
        {seq, Ref, N} -> N
    end.

borrow_pooled_sock(Target) ->
    Owner = ensure_owner(),
    Ref = make_ref(),
    Owner ! {borrow_sock, Target, self(), Ref},
    receive
        {sock, Ref, Res} -> Res
    end.

return_pooled_sock(Target, Sock) ->
    Owner = ensure_owner(),
    case gen_tcp:controlling_process(Sock, Owner) of
        ok -> Owner ! {return_sock, Target, Sock};
        {error, _} -> _ = gen_tcp:close(Sock)
    end.

invalidate_pooled_socks(Target) ->
    Owner = ensure_owner(),
    Owner ! {invalidate_pool, Target}.

%% -------------------------------------------------------------------
%% Address Parsing, Framed Protocol (v1) & Handshake
%% -------------------------------------------------------------------

parse_octo_addr(PrimaryEnv, LegacyEnv) ->
    Raw = case os:getenv(PrimaryEnv) of
        false ->
            case LegacyEnv of
                "" -> false;
                _ -> os:getenv(LegacyEnv)
            end;
        "" ->
            case LegacyEnv of
                "" -> false;
                _ -> os:getenv(LegacyEnv)
            end;
        V -> V
    end,
    case Raw of
        false -> {error, list_to_binary("missing " ++ PrimaryEnv)};
        "" -> {error, list_to_binary("missing " ++ PrimaryEnv)};
        "tcp://" ++ Rest ->
            parse_tcp_addr(Rest);
        "unix://" ++ Path ->
            {ok, {unix, Path}};
        Path ->
            {ok, {unix, Path}}
    end.

parse_tcp_addr(Str) ->
    case string:split(Str, ":", trailing) of
        [Host, PortStr] ->
            case string:to_integer(PortStr) of
                {Port, ""} when Port > 0 ->
                    HostClean = case Host of "" -> "127.0.0.1"; H -> H end,
                    {ok, {tcp, HostClean, Port}};
                _ ->
                    {error, list_to_binary("invalid tcp port in " ++ Str)}
            end;
        _ ->
            {error, list_to_binary("invalid tcp addr: " ++ Str)}
    end.

connect_addr({unix, Path}, TimeoutMs) ->
    gen_tcp:connect({local, Path}, 0, [binary, {active, false}, {packet, raw}], TimeoutMs);
connect_addr({tcp, Host, Port}, TimeoutMs) ->
    gen_tcp:connect(Host, Port, [binary, {active, false}, {packet, raw}, {nodelay, true}], TimeoutMs).

schema_hash_bin() ->
    case os:getenv("OCTO_SCHEMA_HASH") of
        false -> <<>>;
        S -> list_to_binary(S)
    end.

client_handshake(Sock, TimeoutMs) ->
    Hash = schema_hash_bin(),
    Buf = <<"OCTO", 1:8, (byte_size(Hash)):16/little-unsigned, Hash/binary>>,
    case gen_tcp:send(Sock, Buf) of
        ok ->
            case gen_tcp:recv(Sock, 1, TimeoutMs) of
                {ok, <<0:8>>} -> ok;
                {ok, <<_:8>>} ->
                    case gen_tcp:recv(Sock, 2, TimeoutMs) of
                        {ok, <<MLen:16/little-unsigned>>} ->
                            Msg = case MLen of
                                0 -> <<>>;
                                _ ->
                                    case gen_tcp:recv(Sock, MLen, TimeoutMs) of
                                        {ok, M} -> M;
                                        _ -> <<>>
                                    end
                            end,
                            {error, {rejected, <<"octopurs handshake rejected: ", Msg/binary>>}};
                        {error, E} ->
                            {error, E}
                    end;
                {error, E} ->
                    {error, E}
            end;
        {error, E} ->
            {error, E}
    end.

server_handshake(Sock) ->
    case gen_tcp:recv(Sock, 7, 10000) of
        {ok, <<"OCTO", 1:8, HLen:16/little-unsigned>>} ->
            GotRes = case HLen of
                0 -> {ok, <<>>};
                _ -> gen_tcp:recv(Sock, HLen, 10000)
            end,
            case GotRes of
                {ok, Got} ->
                    Expected = schema_hash_bin(),
                    case Expected =:= <<>> orelse Got =:= Expected of
                        true ->
                            gen_tcp:send(Sock, <<0:8>>);
                        false ->
                            Msg = iolist_to_binary(
                                io_lib:format("schema hash mismatch: got ~s expected ~s", [Got, Expected])
                            ),
                            _ = gen_tcp:send(Sock, <<1:8, (byte_size(Msg)):16/little-unsigned, Msg/binary>>),
                            {error, mismatch}
                    end;
                {error, E} ->
                    {error, E}
            end;
        {ok, _Bad} ->
            Msg = <<"invalid protocol magic or version">>,
            _ = gen_tcp:send(Sock, <<1:8, (byte_size(Msg)):16/little-unsigned, Msg/binary>>),
            {error, invalid_magic};
        {error, E} ->
            {error, E}
    end.

encode_frame(ReqId, OpId, Flags, Status, Payload) ->
    P = ensure_binary(Payload),
    <<(byte_size(P)):32/little-unsigned, ReqId:32/little-unsigned, OpId:16/little-unsigned, Flags:8, Status:8, P/binary>>.

write_frame(Sock, ReqId, OpId, Flags, Status, Payload) ->
    gen_tcp:send(Sock, encode_frame(ReqId, OpId, Flags, Status, Payload)).

read_frame(Sock, TimeoutMs) ->
    case gen_tcp:recv(Sock, 12, TimeoutMs) of
        {ok, <<PLen:32/little-unsigned, ReqId:32/little-unsigned, OpId:16/little-unsigned, Flags:8, Status:8>>} ->
            case PLen of
                0 -> {ok, {ReqId, OpId, Flags, Status, <<>>}};
                _ ->
                    case gen_tcp:recv(Sock, PLen, TimeoutMs) of
                        {ok, Body} -> {ok, {ReqId, OpId, Flags, Status, Body}};
                        {error, E} -> {error, E}
                    end
            end;
        {error, E} ->
            {error, E}
    end.

call_timeout_ms() ->
    Base = case os:getenv("OCTO_CALL_TIMEOUT_MS") of
        false -> 30000;
        "" -> 30000;
        S ->
            case string:to_integer(S) of
                {N, ""} when N > 0 -> N;
                _ -> 30000
            end
    end,
    case erlang:get(octo_timeout_ms) of
        Scoped when is_integer(Scoped), Scoped > 0, Scoped < Base -> Scoped;
        _ -> Base
    end.

stream_window_size() ->
    case os:getenv("OCTO_STREAM_WINDOW") of
        false -> 64;
        "" -> 64;
        S ->
            case string:to_integer(S) of
                {N, ""} when N > 0 -> N;
                _ -> 64
            end
    end.

dial_peer(TargetBin, TimeoutMs) ->
    Upper = string:uppercase(binary_to_list(TargetBin)),
    case parse_octo_addr("OCTO_ADDR_" ++ Upper, "OCTO_SOCK_" ++ Upper) of
        {error, Msg} -> {error, Msg};
        {ok, Addr} -> dial_peer_loop(TargetBin, Addr, TimeoutMs, 100, <<"unknown error">>)
    end.

dial_peer_loop(TargetBin, _Addr, _TimeoutMs, 0, LastErr) ->
    {error, <<"connect (", TargetBin/binary, "): ", LastErr/binary>>};
dial_peer_loop(TargetBin, Addr, TimeoutMs, Left, _LastErr) ->
    case connect_addr(Addr, min(TimeoutMs, 5000)) of
        {ok, Sock} ->
            case client_handshake(Sock, min(TimeoutMs, 5000)) of
                ok -> {ok, Sock};
                {error, {rejected, Msg}} ->
                    _ = gen_tcp:close(Sock),
                    {error, Msg};
                {error, Reason} ->
                    _ = gen_tcp:close(Sock),
                    timer:sleep(25),
                    dial_peer_loop(TargetBin, Addr, TimeoutMs, Left - 1, format_err(Reason))
            end;
        {error, Reason} ->
            timer:sleep(25),
            dial_peer_loop(TargetBin, Addr, TimeoutMs, Left - 1, format_err(Reason))
    end.

format_err(B) when is_binary(B) -> B;
format_err(R) -> iolist_to_binary(io_lib:format("~p", [R])).

borrow_or_dial(TargetBin, TimeoutMs) ->
    case borrow_pooled_sock(TargetBin) of
        {ok, Sock} -> {ok, Sock};
        none -> dial_peer(TargetBin, TimeoutMs)
    end.

%% -------------------------------------------------------------------
%% Client RPCs (Unary, Fire-and-Forget, Credited Stream)
%% -------------------------------------------------------------------

callUdsImpl(Target, OpId, Site, Payload, OnErr, OnOk) ->
    fun() ->
        T0 = erlang:monotonic_time(nanosecond),
        TargetBin = ensure_binary(Target),
        SiteBin = ensure_binary(Site),
        PL = ensure_binary(Payload),
        {WireFlags, WirePL, ChildSpan} = make_outgoing_trace_payload(0, PL),
        TimeoutMs = call_timeout_ms(),
        case call_peer_retry(TargetBin, OpId, WireFlags, WirePL, TimeoutMs, 0, <<"unknown error">>) of
            {ok, Reply} ->
                Ms = (erlang:monotonic_time(nanosecond) - T0) / 1000000.0,
                emit_rpc_metric(TargetBin, OpId, "ok", Ms),
                maybe_log_ipc(TargetBin, OpId, SiteBin, byte_size(PL), byte_size(Reply), Ms, <<"">>, ChildSpan),
                (OnOk(Reply))();
            {error, Msg} ->
                Ms = (erlang:monotonic_time(nanosecond) - T0) / 1000000.0,
                emit_rpc_metric(TargetBin, OpId, "error", Ms),
                (OnErr(Msg))()
        end
    end.

call_peer_retry(_Target, _OpId, _Flags, _PL, _TimeoutMs, 6, LastErr) ->
    {error, LastErr};
call_peer_retry(Target, OpId, Flags, PL, TimeoutMs, Attempt, _LastErr) ->
    if
        Attempt > 0 -> timer:sleep(min(50 * Attempt, 250));
        true -> ok
    end,
    case borrow_or_dial(Target, TimeoutMs) of
        {error, Msg} ->
            case binary:match(Msg, <<"handshake rejected:">>) of
                nomatch -> call_peer_retry(Target, OpId, Flags, PL, TimeoutMs, Attempt + 1, Msg);
                _ -> {error, Msg}
            end;
        {ok, Sock} ->
            ReqId = next_seq(),
            case write_frame(Sock, ReqId, OpId, Flags, 0, PL) of
                {error, Reason} ->
                    _ = gen_tcp:close(Sock),
                    invalidate_pooled_socks(Target),
                    call_peer_retry(Target, OpId, Flags, PL, TimeoutMs, Attempt + 1, format_err(Reason));
                ok ->
                    case read_frame(Sock, TimeoutMs) of
                        {ok, {_Rid, _Oid, _Fl, 0, Body}} ->
                            return_pooled_sock(Target, Sock),
                            {ok, Body};
                        {ok, {_Rid, _Oid, _Fl, _St, ErrBody}} ->
                            return_pooled_sock(Target, Sock),
                            {error, ErrBody};
                        {error, timeout} ->
                            _ = write_frame(Sock, ReqId, OpId, 4, 0, <<>>),
                            _ = gen_tcp:close(Sock),
                            {error, iolist_to_binary(
                                io_lib:format("octopurs RPC timeout calling ~s#~p", [Target, OpId])
                            )};
                        {error, Reason} ->
                            _ = gen_tcp:close(Sock),
                            invalidate_pooled_socks(Target),
                            call_peer_retry(Target, OpId, Flags, PL, TimeoutMs, Attempt + 1, format_err(Reason))
                    end
            end
    end.

callForgetUdsImpl(Target, OpId, Site, Payload, OnErr, OnDone) ->
    fun() ->
        T0 = erlang:monotonic_time(nanosecond),
        TargetBin = ensure_binary(Target),
        SiteBin = ensure_binary(Site),
        PL = ensure_binary(Payload),
        {WireFlags, WirePL, ChildSpan} = make_outgoing_trace_payload(6, PL),
        TimeoutMs = call_timeout_ms(),
        case call_forget_retry(TargetBin, OpId, WireFlags, WirePL, TimeoutMs, 0, <<"unknown error">>) of
            ok ->
                Ms = (erlang:monotonic_time(nanosecond) - T0) / 1000000.0,
                emit_rpc_metric(TargetBin, OpId, "ok", Ms),
                maybe_log_ipc(TargetBin, OpId, SiteBin, byte_size(PL), 0, Ms, <<" forget">>, ChildSpan),
                OnDone();
            {error, Msg} ->
                Ms = (erlang:monotonic_time(nanosecond) - T0) / 1000000.0,
                emit_rpc_metric(TargetBin, OpId, "error", Ms),
                (OnErr(Msg))()
        end
    end.

call_forget_retry(_Target, _OpId, _Flags, _PL, _TimeoutMs, 6, LastErr) ->
    {error, LastErr};
call_forget_retry(Target, OpId, Flags, PL, TimeoutMs, Attempt, _LastErr) ->
    if
        Attempt > 0 -> timer:sleep(min(50 * Attempt, 250));
        true -> ok
    end,
    case borrow_or_dial(Target, TimeoutMs) of
        {error, Msg} ->
            case binary:match(Msg, <<"handshake rejected:">>) of
                nomatch -> call_forget_retry(Target, OpId, Flags, PL, TimeoutMs, Attempt + 1, Msg);
                _ -> {error, Msg}
            end;
        {ok, Sock} ->
            ReqId = next_seq(),
            case write_frame(Sock, ReqId, OpId, Flags, 0, PL) of
                ok ->
                    return_pooled_sock(Target, Sock),
                    ok;
                {error, Reason} ->
                    _ = gen_tcp:close(Sock),
                    invalidate_pooled_socks(Target),
                    call_forget_retry(Target, OpId, Flags, PL, TimeoutMs, Attempt + 1, format_err(Reason))
            end
    end.

callStreamUdsImpl(Target, OpId, Site, Payload, OnChunk, OnErr, OnDone) ->
    fun() ->
        T0 = erlang:monotonic_time(nanosecond),
        TargetBin = ensure_binary(Target),
        SiteBin = ensure_binary(Site),
        PL = ensure_binary(Payload),
        {WireFlags, WirePL, ChildSpan} = make_outgoing_trace_payload(0, PL),
        TimeoutMs = call_timeout_ms(),
        case dial_peer(TargetBin, TimeoutMs) of
            {error, Msg} ->
                emit_rpc_metric(TargetBin, OpId, "error", (erlang:monotonic_time(nanosecond) - T0) / 1000000.0),
                (OnErr(Msg))();
            {ok, Sock} ->
                ReqId = next_seq(),
                case write_frame(Sock, ReqId, OpId, WireFlags, 0, WirePL) of
                    {error, Reason} ->
                        _ = gen_tcp:close(Sock),
                        emit_rpc_metric(TargetBin, OpId, "error", (erlang:monotonic_time(nanosecond) - T0) / 1000000.0),
                        (OnErr(format_err(Reason)))();
                    ok ->
                        RefillAt = max(stream_window_size() div 2, 1),
                        stream_read_loop(Sock, TargetBin, SiteBin, ReqId, OpId, byte_size(PL), TimeoutMs, RefillAt, 0, 0, 0, T0, ChildSpan, OnChunk, OnErr, OnDone)
                end
        end
    end.

stream_read_loop(Sock, Target, Site, ReqId, OpId, InLen, TimeoutMs, RefillAt, Unacked, Chunks, OutLen, T0, ChildSpan, OnChunk, OnErr, OnDone) ->
    case read_frame(Sock, TimeoutMs) of
        {ok, {_Rid, _Oid, Flags, Status, Body}} when Status =/= 0 orelse Flags =:= 3 ->
            _ = gen_tcp:close(Sock),
            emit_rpc_metric(Target, OpId, "error", (erlang:monotonic_time(nanosecond) - T0) / 1000000.0),
            (OnErr(Body))();
        {ok, {_Rid, _Oid, 1, 0, Body}} ->
            (OnChunk(Body))(),
            Un1 = Unacked + 1,
            Un2 = case Un1 >= RefillAt of
                true ->
                    _ = write_frame(Sock, ReqId, OpId, 5, 0, <<Un1:32/little-unsigned>>),
                    0;
                false ->
                    Un1
            end,
            stream_read_loop(Sock, Target, Site, ReqId, OpId, InLen, TimeoutMs, RefillAt, Un2, Chunks + 1, OutLen + byte_size(Body), T0, ChildSpan, OnChunk, OnErr, OnDone);
        {ok, _EndFrame} ->
            _ = gen_tcp:close(Sock),
            Ms = (erlang:monotonic_time(nanosecond) - T0) / 1000000.0,
            emit_rpc_metric(Target, OpId, "ok", Ms),
            Tag = iolist_to_binary(io_lib:format(" stream chunks=~p", [Chunks])),
            maybe_log_ipc(Target, OpId, Site, InLen, OutLen, Ms, Tag, ChildSpan),
            OnDone();
        {error, timeout} ->
            _ = write_frame(Sock, ReqId, OpId, 4, 0, <<>>),
            _ = gen_tcp:close(Sock),
            emit_rpc_metric(Target, OpId, "error", (erlang:monotonic_time(nanosecond) - T0) / 1000000.0),
            (OnErr(<<"octopurs stream timeout">>))();
        {error, Reason} ->
            _ = gen_tcp:close(Sock),
            emit_rpc_metric(Target, OpId, "error", (erlang:monotonic_time(nanosecond) - T0) / 1000000.0),
            (OnErr(format_err(Reason)))()
    end.

maybe_log_ipc(Target, OpId, Site, InLen, OutLen, Ms, ExtraTag, ChildSpan) ->
    AbBytes = case erlang:erase(octo_last_auto_shm_bytes) of
        undefined -> 0;
        N -> N
    end,
    case os:getenv("OCTO_TRACE") of
        "1" ->
            Self = case os:getenv("OCTO_SELF") of
                false -> "erlang";
                "" -> "erlang";
                S -> S
            end,
            Tid = case erlang:get(octo_http_ctx) of
                #{traceId := T} -> ensure_binary(T);
                _ -> <<>>
            end,
            TraceTag = case {Tid, ChildSpan} of
                {<<>>, <<>>} -> <<>>;
                {_, <<>>} -> <<" trace=", Tid/binary>>;
                {<<>>, _} -> <<" span=", ChildSpan/binary>>;
                _ -> <<" trace=", Tid/binary, " span=", ChildSpan/binary>>
            end,
            AbTag = case AbBytes > 0 of
                true -> iolist_to_binary(io_lib:format(" [auto-shm=~pB]", [AbBytes]));
                false -> <<>>
            end,
            io:format(
                standard_error,
                "[ipc] ~s -> ~s#~p (~s)~s~s~s in=~pB out=~pB ~.2fms~n",
                [Self, Target, OpId, Site, TraceTag, ExtraTag, AbTag, InLen, OutLen, Ms]
            );
        _ ->
            ok
    end.

%% -------------------------------------------------------------------
%% Responder (single-shot unary + credit-windowed streaming)
%% -------------------------------------------------------------------

start_responder(ReqId, OpId, WriterPid, CancelAtomic, IsNoop) ->
    InitCredits = stream_window_size(),
    spawn(fun() ->
        responder_loop(#{
            req_id => ReqId,
            op_id => OpId,
            writer => WriterPid,
            cancel => CancelAtomic,
            noop => IsNoop,
            replied => false,
            credits => InitCredits,
            waiters => []
        })
    end).

responder_loop(St = #{req_id := ReqId, op_id := OpId, writer := Writer, cancel := Cancel, noop := Noop, replied := Replied, credits := Credits, waiters := Waiters}) ->
    receive
        {reply_ok, Payload} ->
            case Replied orelse Noop orelse atomics:get(Cancel, 1) =/= 0 of
                true -> ok;
                false -> Writer ! {write_frame, ReqId, OpId, 0, 0, Payload}
            end,
            flush_waiters(Waiters, false);
        {reply_err, Msg} ->
            case Replied orelse Noop orelse atomics:get(Cancel, 1) =/= 0 of
                true -> ok;
                false -> Writer ! {write_frame, ReqId, OpId, 0, 1, Msg}
            end,
            flush_waiters(Waiters, false);
        {send_end} ->
            case Replied orelse Noop orelse atomics:get(Cancel, 1) =/= 0 of
                true -> ok;
                false -> Writer ! {write_frame, ReqId, OpId, 2, 0, <<>>}
            end,
            flush_waiters(Waiters, false);
        {handler_exited, ReasonBin} ->
            case Replied orelse Noop orelse atomics:get(Cancel, 1) =/= 0 of
                true -> ok;
                false -> Writer ! {write_frame, ReqId, OpId, 0, 1, ReasonBin}
            end,
            flush_waiters(Waiters, false);
        cancel ->
            atomics:put(Cancel, 1, 1),
            flush_waiters(Waiters, false),
            ok;
        {acquire_credit, From, Ref} ->
            case Replied orelse atomics:get(Cancel, 1) =/= 0 of
                true ->
                    From ! {credit_res, Ref, false},
                    responder_loop(St);
                false when Credits > 0 ->
                    From ! {credit_res, Ref, true},
                    responder_loop(St#{credits := Credits - 1});
                false ->
                    responder_loop(St#{waiters := Waiters ++ [{From, Ref}]})
            end;
        {send_chunk, Payload} ->
            case Replied orelse Noop orelse atomics:get(Cancel, 1) =/= 0 of
                true -> ok;
                false -> Writer ! {write_frame, ReqId, OpId, 1, 0, Payload}
            end,
            responder_loop(St);
        {add_credits, N} when N > 0 ->
            {NewCredits, NewWaiters} = grant_credits(Credits + N, Waiters),
            responder_loop(St#{credits := NewCredits, waiters := NewWaiters});
        _ ->
            responder_loop(St)
    end.

grant_credits(C, []) -> {C, []};
grant_credits(0, Ws) -> {0, Ws};
grant_credits(C, [{From, Ref} | Rest]) ->
    From ! {credit_res, Ref, true},
    grant_credits(C - 1, Rest).

flush_waiters([], _) -> ok;
flush_waiters([{From, Ref} | Rest], Val) ->
    From ! {credit_res, Ref, Val},
    flush_waiters(Rest, Val).

replyOk(RespPid, Payload) ->
    fun() ->
        RespPid ! {reply_ok, ensure_binary(Payload)},
        unit
    end.

replyErr(RespPid, Msg) ->
    fun() ->
        RespPid ! {reply_err, ensure_binary(Msg)},
        unit
    end.

sendStreamChunk(RespPid, Payload) ->
    fun() ->
        MRef = monitor(process, RespPid),
        Ref = make_ref(),
        RespPid ! {acquire_credit, self(), Ref},
        Allowed = receive
            {credit_res, Ref, Ok} ->
                demonitor(MRef, [flush]),
                Ok;
            {'DOWN', MRef, process, RespPid, _} ->
                false
        end,
        case Allowed of
            true -> RespPid ! {send_chunk, ensure_binary(Payload)};
            false -> ok
        end,
        unit
    end.

sendStreamEnd(RespPid) ->
    fun() ->
        RespPid ! {send_end},
        unit
    end.

%% -------------------------------------------------------------------
%% UDS / TCP Concurrent Server (BEAM process-per-connection & request)
%% -------------------------------------------------------------------

servePublicHttpImpl(_Handler) ->
    fun() ->
        erlang:error(<<"@Erlang is not a public HTTP gateway">>)
    end.

dispatchEmbeddedImpl(_Handler, _OpId, _Payload) ->
    fun() ->
        erlang:error(<<"dispatchEmbeddedImpl is only supported on embeddable --lib targets">>)
    end.

dispatchEmbeddedStreamImpl(_Handler, _OpId, _Payload, _OnChunk) ->
    fun() ->
        erlang:error(<<"dispatchEmbeddedStreamImpl is only supported on embeddable --lib targets">>)
    end.

serveUdsImpl(Handler) ->
    fun() ->
        case parse_octo_addr("OCTO_LISTEN", "OCTO_LISTEN_SOCK") of
            {error, Msg} -> erlang:error(Msg);
            {ok, Addr} ->
                IsUnix = case Addr of {unix, _} -> true; _ -> false end,
                persistent_term:put({octo_runtime, default_auto_shm}, IsUnix andalso auto_shm_threshold() > 0 andalso auto_shm_run_dir_set()),
                {LSock, CleanupPath} = listen_addr(Addr),
                Self = self(),
                case gen_event:swap_handler(erl_signal_server, {erl_signal_handler, []}, {?MODULE, Self}) of
                    ok -> ok;
                    _ -> _ = gen_event:add_handler(erl_signal_server, ?MODULE, Self)
                end,
                AcceptPid = spawn(fun() -> accept_loop(LSock, Handler) end),
                AMon = monitor(process, AcceptPid),
                receive
                    octo_sigterm -> ok;
                    {'DOWN', AMon, process, AcceptPid, _} -> ok
                end,
                _ = gen_tcp:close(LSock),
                run_shutdown_hooks(),
                case CleanupPath of
                    none -> ok;
                    P -> _ = file:delete(P)
                end,
                unit
        end
    end.

listen_addr({unix, Path}) ->
    _ = file:delete(Path),
    Opts = [{ifaddr, {local, Path}}, binary, {active, false}, {packet, raw}, {reuseaddr, true}],
    case gen_tcp:listen(0, Opts) of
        {ok, LSock} -> {LSock, Path};
        {error, Reason} ->
            erlang:error(iolist_to_binary(io_lib:format("listen unix ~s: ~p", [Path, Reason])))
    end;
listen_addr({tcp, Host, Port}) ->
    IpOpt = case inet:parse_address(Host) of
        {ok, Ip} -> [{ip, Ip}];
        _ -> []
    end,
    Opts = IpOpt ++ [binary, {active, false}, {packet, raw}, {reuseaddr, true}, {nodelay, true}],
    case gen_tcp:listen(Port, Opts) of
        {ok, LSock} -> {LSock, none};
        {error, Reason} ->
            erlang:error(iolist_to_binary(io_lib:format("listen tcp ~s:~p: ~p", [Host, Port, Reason])))
    end.

accept_loop(LSock, Handler) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            ConnPid = spawn(fun() -> handle_conn(Sock, Handler) end),
            _ = gen_tcp:controlling_process(Sock, ConnPid),
            ConnPid ! sock_ready,
            accept_loop(LSock, Handler);
        {error, closed} ->
            ok;
        {error, _} ->
            accept_loop(LSock, Handler)
    end.

handle_conn(Sock, Handler) ->
    receive sock_ready -> ok end,
    case server_handshake(Sock) of
        ok ->
            WriterPid = spawn(fun() -> conn_writer_loop(Sock) end),
            ActTab = ets:new(octo_conn_act, [set, public]),
            conn_read_loop(Sock, WriterPid, ActTab, Handler),
            lists:foreach(
                fun({_ReqId, CancelAtomic, RespPid}) ->
                    atomics:put(CancelAtomic, 1, 1),
                    RespPid ! cancel
                end,
                ets:tab2list(ActTab)
            ),
            ets:delete(ActTab),
            WriterPid ! stop,
            _ = gen_tcp:close(Sock),
            ok;
        {error, _} ->
            _ = gen_tcp:close(Sock),
            ok
    end.

conn_writer_loop(Sock) ->
    receive
        stop -> ok;
        {write_frame, ReqId, OpId, Flags, Status, Payload} ->
            case write_frame(Sock, ReqId, OpId, Flags, Status, Payload) of
                ok -> conn_writer_loop(Sock);
                {error, _} -> ok
            end
    end.

conn_read_loop(Sock, WriterPid, ActTab, Handler) ->
    case read_frame(Sock, infinity) of
        {error, _} ->
            ok;
        {ok, {ReqId, OpId, RawFlags, _St, RawPayload}} ->
            {Flags, Payload, TraceCtx} = unpack_incoming_trace_payload(RawFlags, RawPayload),
            case Flags of
                4 ->
                    case ets:lookup(ActTab, ReqId) of
                        [{ReqId, CancelAtomic, RespPid}] ->
                            atomics:put(CancelAtomic, 1, 1),
                            RespPid ! cancel;
                        _ -> ok
                    end,
                    conn_read_loop(Sock, WriterPid, ActTab, Handler);
                5 ->
                    case Payload of
                        <<Credit:32/little-unsigned, _/binary>> ->
                            case ets:lookup(ActTab, ReqId) of
                                [{ReqId, _CancelAtomic, RespPid}] ->
                                    RespPid ! {add_credits, Credit};
                                _ -> ok
                            end;
                        _ -> ok
                    end,
                    conn_read_loop(Sock, WriterPid, ActTab, Handler);
                7 ->
                    WriterPid ! {write_frame, 0, 0, 7, 1, <<"uds-only">>},
                    conn_read_loop(Sock, WriterPid, ActTab, Handler);
                6 ->
                    CancelAtomic = atomics:new(1, [{signed, true}]),
                    RespPid = start_responder(ReqId, OpId, WriterPid, CancelAtomic, true),
                    spawn(fun() ->
                        case TraceCtx of undefined -> ok; _ -> erlang:put(octo_http_ctx, TraceCtx) end,
                        erlang:put(octo_cancel_flag, CancelAtomic),
                        try
                            (((Handler(OpId))(Payload))(RespPid))()
                        catch
                            _:_ -> ok
                        end
                    end),
                    conn_read_loop(Sock, WriterPid, ActTab, Handler);
                _ ->
                    CancelAtomic = atomics:new(1, [{signed, true}]),
                    RespPid = start_responder(ReqId, OpId, WriterPid, CancelAtomic, false),
                    ets:insert(ActTab, {ReqId, CancelAtomic, RespPid}),
                    spawn(fun() ->
                        case TraceCtx of undefined -> ok; _ -> erlang:put(octo_http_ctx, TraceCtx) end,
                        erlang:put(octo_cancel_flag, CancelAtomic),
                        try
                            (((Handler(OpId))(Payload))(RespPid))()
                        catch
                            Class:Reason:Stack ->
                                Top = case Stack of [H | _] -> H; [] -> none end,
                                ErrBin = iolist_to_binary(io_lib:format("~p:~p at ~p", [Class, Reason, Top])),
                                RespPid ! {handler_exited, ErrBin}
                        after
                            RespPid ! {handler_exited, <<"handler dropped responder">>},
                            try ets:delete(ActTab, ReqId) catch _:_ -> ok end
                        end
                    end),
                    conn_read_loop(Sock, WriterPid, ActTab, Handler)
            end
    end.

%% -------------------------------------------------------------------
%% erl_signal_server gen_event callbacks (graceful SIGTERM/SIGINT)
%% -------------------------------------------------------------------

init({ServerPid, _Old}) -> {ok, ServerPid};
init(ServerPid) -> {ok, ServerPid}.

handle_event(sigterm, ServerPid) ->
    ServerPid ! octo_sigterm,
    {ok, ServerPid};
handle_event(sigint, ServerPid) ->
    ServerPid ! octo_sigterm,
    {ok, ServerPid};
handle_event(_Other, ServerPid) ->
    {ok, ServerPid}.

handle_call(_Req, State) -> {ok, ok, State}.
handle_info(_Info, State) -> {ok, State}.
terminate(_Arg, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.
