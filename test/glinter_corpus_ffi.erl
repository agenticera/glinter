-module(glinter_corpus_ffi).
-export([schedulers_online/0, with_timeout/2]).

schedulers_online() ->
    erlang:system_info(schedulers_online).

%% An eunit test that may run for up to Seconds instead of the default 5.
with_timeout(Seconds, Fun) ->
    {timeout, Seconds, Fun}.
