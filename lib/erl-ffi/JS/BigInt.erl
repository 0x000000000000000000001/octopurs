-module(jS_bigInt@foreign).
-export([
    fromStringImpl/3,
    fromStringAsImpl/4,
    fromInt/1,
    fromNumberImpl/3,
    fromTypeLevelInt/1,
    toNumber/1,
    biAdd/2,
    biMul/2,
    biZero/0,
    biOne/0,
    biSub/2,
    biMod/2,
    biDiv/2,
    biDegree/1,
    pow/2,
    'or'/2,
    'not'/1,
    'xor'/2,
    'and'/2,
    shl/2,
    shr/2,
    biEquals/2,
    biCompare/2,
    toString/1,
    asIntN/2,
    asUintN/2,
    toStringAs/2
]).

parse_bigint(Bin) ->
    S = string:trim(Bin),
    case S of
        <<>> -> error;
        <<"-", Rest/binary>> ->
            case parse_unsigned(Rest) of
                {ok, V} -> {ok, -V};
                error -> error
            end;
        <<"+", Rest/binary>> ->
            parse_unsigned(Rest);
        _ ->
            parse_unsigned(S)
    end.

parse_unsigned(<<"0x", Rest/binary>>) -> parse_base(Rest, 16);
parse_unsigned(<<"0X", Rest/binary>>) -> parse_base(Rest, 16);
parse_unsigned(<<"0o", Rest/binary>>) -> parse_base(Rest, 8);
parse_unsigned(<<"0O", Rest/binary>>) -> parse_base(Rest, 8);
parse_unsigned(<<"0b", Rest/binary>>) -> parse_base(Rest, 2);
parse_unsigned(<<"0B", Rest/binary>>) -> parse_base(Rest, 2);
parse_unsigned(Rest) -> parse_base(Rest, 10).

parse_base(<<>>, _) ->
    error;
parse_base(Bin, Base) ->
    try {ok, binary_to_integer(Bin, Base)}
    catch error:badarg -> error
    end.

fromStringImpl(Just, Nothing, Str) ->
    case parse_bigint(Str) of
        {ok, V} -> Just(V);
        error -> Nothing
    end.

fromStringAsImpl(Just, Nothing, Radix, Str) ->
    S = string:trim(Str),
    try Just(binary_to_integer(S, Radix))
    catch error:badarg -> Nothing
    end.

fromInt(N) -> N.

fromNumberImpl(Just, Nothing, N) ->
    try
        I = trunc(N),
        case I == N of
            true -> Just(I);
            false -> Nothing
        end
    catch
        _:_ -> Nothing
    end.

fromTypeLevelInt(Str) ->
    binary_to_integer(string:trim(Str)).

toNumber(N) -> float(N).

biAdd(A, B) -> A + B.
biMul(A, B) -> A * B.
biZero() -> 0.
biOne() -> 1.
biSub(A, B) -> A - B.
biMod(_A, 0) -> 0;
biMod(A, B) -> A rem B.
biDiv(_A, 0) -> 0;
biDiv(A, B) -> A div B.
biDegree(A) -> abs(A).

pow(_, E) when E < 0 -> 0;
pow(_, 0) -> 1;
pow(B, E) -> pow_loop(B, E, 1).

pow_loop(_B, 0, Acc) -> Acc;
pow_loop(B, E, Acc) when (E band 1) =:= 1 -> pow_loop(B * B, E bsr 1, Acc * B);
pow_loop(B, E, Acc) -> pow_loop(B * B, E bsr 1, Acc).

'or'(A, B) -> A bor B.
'not'(A) -> bnot A.
'xor'(A, B) -> A bxor B.
'and'(A, B) -> A band B.
shl(A, B) -> A bsl B.
shr(A, B) -> A bsr B.

biEquals(A, B) -> A =:= B.

biCompare(A, B) when A < B -> -1;
biCompare(A, B) when A > B -> 1;
biCompare(_, _) -> 0.

toString(N) -> integer_to_binary(N).

asUintN(Bits, _N) when Bits =< 0 -> 0;
asUintN(Bits, N) -> N band ((1 bsl Bits) - 1).

asIntN(Bits, _N) when Bits =< 0 -> 0;
asIntN(Bits, N) ->
    U = N band ((1 bsl Bits) - 1),
    Half = 1 bsl (Bits - 1),
    case U >= Half of
        true -> U - (1 bsl Bits);
        false -> U
    end.

toStringAs(Radix, N) ->
    string:lowercase(integer_to_binary(N, Radix)).
