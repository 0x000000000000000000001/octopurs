-module(data_uUID@foreign).
-export([getUUIDImpl/0, validateV4UUID/1, getUUID3Impl/2, getUUID5Impl/2]).

hex_char(N) when N < 10 -> $0 + N;
hex_char(N) -> $a + (N - 10).

hex_bytes(Bin) ->
    << <<(hex_char(X bsr 4)):8, (hex_char(X band 16#0f)):8>> || <<X:8>> <= Bin >>.

format_uuid(<<A:4/binary, B:2/binary, C:2/binary, D:2/binary, E:6/binary>>) ->
    <<(hex_bytes(A))/binary, "-", (hex_bytes(B))/binary, "-",
      (hex_bytes(C))/binary, "-", (hex_bytes(D))/binary, "-",
      (hex_bytes(E))/binary>>.

getUUIDImpl() ->
    fun() ->
        <<R1:6/binary, B6:8, B7:8, B8:8, R2:7/binary>> = crypto:strong_rand_bytes(16),
        V4 = <<R1/binary, ((B6 band 16#0f) bor 16#40):8, B7:8, ((B8 band 16#3f) bor 16#80):8, R2/binary>>,
        format_uuid(V4)
    end.

is_hex(C) ->
    (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F).

hex_val(C) when C >= $0, C =< $9 -> C - $0;
hex_val(C) when C >= $a, C =< $f -> C - $a + 10;
hex_val(C) when C >= $A, C =< $F -> C - $A + 10.

validateV4UUID(<<"00000000-0000-0000-0000-000000000000">>) ->
    true;
validateV4UUID(Bin) when is_binary(Bin), byte_size(Bin) =:= 36 ->
    case Bin of
        <<A:8/binary, "-", B:4/binary, "-", V:8, C:3/binary, "-", Var:8, D:3/binary, "-", E:12/binary>> ->
            (V >= $1 andalso V =< $5)
                andalso (Var =:= $8 orelse Var =:= $9 orelse Var =:= $a orelse Var =:= $b orelse Var =:= $A orelse Var =:= $B)
                andalso all_hex(<<A/binary, B/binary, C/binary, D/binary, E/binary>>);
        _ ->
            false
    end;
validateV4UUID(_) ->
    false.

all_hex(<<>>) -> true;
all_hex(<<C:8, Rest/binary>>) -> is_hex(C) andalso all_hex(Rest).

parse_uuid_bytes(<<A:8/binary, "-", B:4/binary, "-", C:4/binary, "-", D:4/binary, "-", E:12/binary>>) ->
    Hex = <<A/binary, B/binary, C/binary, D/binary, E/binary>>,
    << <<((hex_val(Hi) bsl 4) bor hex_val(Lo)):8>> || <<Hi:8, Lo:8>> <= Hex >>.

getUUID3Impl(Str, Namespace) ->
    Ns = parse_uuid_bytes(Namespace),
    <<R1:6/binary, B6:8, B7:8, B8:8, R2:7/binary>> = crypto:hash(md5, <<Ns/binary, Str/binary>>),
    format_uuid(<<R1/binary, ((B6 band 16#0f) bor 16#30):8, B7:8, ((B8 band 16#3f) bor 16#80):8, R2/binary>>).

getUUID5Impl(Str, Namespace) ->
    Ns = parse_uuid_bytes(Namespace),
    <<R1:6/binary, B6:8, B7:8, B8:8, R2:7/binary, _/binary>> = crypto:hash(sha, <<Ns/binary, Str/binary>>),
    format_uuid(<<R1/binary, ((B6 band 16#0f) bor 16#50):8, B7:8, ((B8 band 16#3f) bor 16#80):8, R2/binary>>).
