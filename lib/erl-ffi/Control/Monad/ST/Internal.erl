-module(control_monad_sT_internal@foreign).
-export([map_/2, pure_/1, bind_/2, run/1, while/2, forImpl/3, foreach/2, newImpl/1, read/1, modifyImpl/2, write/2]).

map_(F, A) ->
    fun() -> F(A()) end.

pure_(A) ->
    fun() -> A end.

bind_(A, F) ->
    fun() -> (F(A()))() end.

run(F) ->
    F().

while(Cond, Body) ->
    fun() -> while_loop(Cond, Body) end.

while_loop(Cond, Body) ->
    case Cond() of
        true ->
            _ = Body(),
            while_loop(Cond, Body);
        false ->
            unit
    end.

forImpl(Lo, Hi, F) ->
    fun() -> for_loop(Lo, Hi, F) end.

for_loop(I, Hi, _F) when I >= Hi -> unit;
for_loop(I, Hi, F) ->
    _ = (F(I))(),
    for_loop(I + 1, Hi, F).

foreach(Arr, F) ->
    fun() ->
        lists:foreach(fun(X) -> _ = (F(X))(), ok end, array:to_list(Arr)),
        unit
    end.

newImpl(Val) ->
    fun() ->
        Ref = make_ref(),
        erlang:put({octo_st_ref, Ref}, Val),
        Ref
    end.

read(Ref) ->
    fun() -> erlang:get({octo_st_ref, Ref}) end.

modifyImpl(F, Ref) ->
    fun() ->
        Cur = erlang:get({octo_st_ref, Ref}),
        #{state := NewState, value := RetVal} = F(Cur),
        erlang:put({octo_st_ref, Ref}, NewState),
        RetVal
    end.

write(Val, Ref) ->
    fun() ->
        erlang:put({octo_st_ref, Ref}, Val),
        Val
    end.
