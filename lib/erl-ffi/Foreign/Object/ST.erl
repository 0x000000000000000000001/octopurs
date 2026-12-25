-module(foreign_object_sT@foreign).
-export([newImpl/0, peekImpl/4, poke/3, deleteImpl/2]).

newImpl() ->
    fun() ->
        Ref = make_ref(),
        Key = {octo_st_obj, Ref},
        erlang:put(Key, #{}),
        case erlang:get(octo_st_scopes) of
            [Top | Rest] -> erlang:put(octo_st_scopes, [[Key | Top] | Rest]);
            _ -> ok
        end,
        Ref
    end.

peekImpl(Just, Nothing, K, Ref) ->
    fun() ->
        M = case erlang:get({octo_st_obj, Ref}) of
            undefined -> #{};
            Map -> Map
        end,
        case maps:find(K, M) of
            {ok, V} -> Just(V);
            error -> Nothing
        end
    end.

poke(K, V, Ref) ->
    fun() ->
        M = case erlang:get({octo_st_obj, Ref}) of
            undefined -> #{};
            Map -> Map
        end,
        erlang:put({octo_st_obj, Ref}, maps:put(K, V, M)),
        Ref
    end.

deleteImpl(K, Ref) ->
    fun() ->
        M = case erlang:get({octo_st_obj, Ref}) of
            undefined -> #{};
            Map -> Map
        end,
        erlang:put({octo_st_obj, Ref}, maps:remove(K, M)),
        Ref
    end.
