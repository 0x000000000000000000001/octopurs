-module(chaosOps@foreign).
-export([getPid/0, sleepMs/1, sleepUs/1]).

getPid() ->
    fun() -> list_to_integer(os:getpid()) end.

sleepMs(Ms) ->
    fun() ->
        if Ms > 0 -> timer:sleep(Ms); true -> ok end,
        unit
    end.

sleepUs(Us) ->
    fun() ->
        if
            Us >= 1000 -> timer:sleep(Us div 1000);
            Us > 0 -> timer:sleep(1);
            true -> ok
        end,
        unit
    end.
