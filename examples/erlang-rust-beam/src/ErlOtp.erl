-module(erlOtp@foreign).
-export([otpVersion/0, sha256Hex/1, etsIncr/1]).

otpVersion() ->
    fun() -> list_to_binary("OTP " ++ erlang:system_info(otp_release)) end.

sha256Hex(Bin) ->
    Digest = crypto:hash(sha256, Bin),
    << <<(hex(X bsr 4)):8, (hex(X band 16#0f)):8>> || <<X:8>> <= Digest >>.

hex(N) when N < 10 -> $0 + N;
hex(N) -> $a + (N - 10).

ensure_ets() ->
    case whereis(octo_ex_beam_ets_owner) of
        undefined ->
            Self = self(),
            Pid = spawn(fun() ->
                T = ets:new(octo_ex_beam_counters, [named_table, public, set]),
                Self ! {ets_ready, T},
                receive stop -> ok end
            end),
            try register(octo_ex_beam_ets_owner, Pid) of
                true ->
                    receive {ets_ready, _} -> octo_ex_beam_counters end
            catch
                error:badarg ->
                    Pid ! stop,
                    ensure_ets()
            end;
        _ ->
            octo_ex_beam_counters
    end.

etsIncr(Key) ->
    fun() ->
        Tab = ensure_ets(),
        ets:update_counter(Tab, Key, {2, 1}, {Key, 0})
    end.
