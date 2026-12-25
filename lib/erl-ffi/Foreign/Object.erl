-module(foreign_object@foreign).
-export([
    '_copyST'/1,
    runST/1,
    '_fmapObject'/0,
    '_foldM'/4,
    '_foldSCObject'/0,
    all/2,
    empty/0,
    size/1,
    '_lookup'/0,
    '_lookupST'/0,
    toArrayWithKey/2,
    keys/1,
    '_mapWithKey'/0
]).

'_copyST'(X) when is_map(X) ->
    fun() ->
        Ref = make_ref(),
        Key = {octo_st_obj, Ref},
        erlang:put(Key, X),
        case erlang:get(octo_st_scopes) of
            [Top | Rest] -> erlang:put(octo_st_scopes, [[Key | Top] | Rest]);
            _ -> ok
        end,
        Ref
    end;
'_copyST'(Ref) when is_reference(Ref) ->
    fun() ->
        case erlang:get({octo_st_obj, Ref}) of
            undefined -> #{};
            M -> M
        end
    end.

runST(Fn) ->
    Prev = case erlang:get(octo_st_scopes) of
        undefined -> [];
        S -> S
    end,
    erlang:put(octo_st_scopes, [[] | Prev]),
    try
        Res = Fn(),
        case is_reference(Res) of
            true ->
                case erlang:erase({octo_st_obj, Res}) of
                    undefined -> #{};
                    M -> M
                end;
            false ->
                Res
        end
    after
        case erlang:get(octo_st_scopes) of
            [Created | Rest] ->
                lists:foreach(fun(K) -> erlang:erase(K) end, Created),
                case Rest of
                    [] -> erlang:erase(octo_st_scopes);
                    _ -> erlang:put(octo_st_scopes, Rest)
                end;
            _ ->
                erlang:erase(octo_st_scopes)
        end
    end.

'_fmapObject'() ->
    fun(M, F) ->
        maps:map(fun(_K, V) -> F(V) end, M)
    end.

'_foldM'(Bind, F, Z, M) ->
    lists:foldl(
        fun({K, V}, Acc) ->
            (Bind(Acc))(fun(A) -> ((F(A))(K))(V) end)
        end,
        Z,
        lists:sort(maps:to_list(M))
    ).

'_foldSCObject'() ->
    fun(M, Z, F, FromMaybe) ->
        Sentinel = make_ref(),
        fold_sc(lists:sort(maps:to_list(M)), Z, F, FromMaybe, Sentinel)
    end.

fold_sc([], Acc, _F, _FromMaybe, _Sentinel) ->
    Acc;
fold_sc([{K, V} | Rest], Acc, F, FromMaybe, Sentinel) ->
    Next = ((FromMaybe(Sentinel))(((F(Acc))(K))(V))),
    case Next =:= Sentinel of
        true -> Acc;
        false -> fold_sc(Rest, Next, F, FromMaybe, Sentinel)
    end.

all(F, M) ->
    lists:all(fun({K, V}) -> (F(K))(V) end, maps:to_list(M)).

empty() -> #{}.

size(M) -> maps:size(M).

'_lookup'() ->
    fun(No, Yes, K, M) ->
        case maps:find(K, M) of
            {ok, V} -> Yes(V);
            error -> No
        end
    end.

'_lookupST'() ->
    fun(No, Yes, K, Ref) ->
        fun() ->
            M = case erlang:get({octo_st_obj, Ref}) of
                undefined -> #{};
                Map -> Map
            end,
            case maps:find(K, M) of
                {ok, V} -> Yes(V);
                error -> No
            end
        end
    end.

toArrayWithKey(F, M) ->
    array:from_list([ (F(K))(V) || {K, V} <- lists:sort(maps:to_list(M)) ]).

keys(M) ->
    array:from_list(lists:sort(maps:keys(M))).

'_mapWithKey'() ->
    fun(M, F) ->
        maps:map(fun(K, V) -> (F(K))(V) end, M)
    end.
