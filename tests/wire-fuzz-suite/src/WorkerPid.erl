-module(workerPid@foreign).
-export([getPid/0]).

getPid() ->
    fun() -> list_to_integer(os:getpid()) end.
