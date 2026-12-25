module ProbeWire
  ( ProbeMsg(..)
  , pmLen
  , probeRust
  , probeJs
  , probePhp
  , probeErl
  , probePy
  ) where

import Prelude
import Octo (Erlang, Go, JS, On, PHP, Python, Rust, call)

data ProbeMsg
  = PMLeaf String
  | PMBranch ProbeMsg

pmLen :: ProbeMsg -> Int
pmLen = case _ of
  PMLeaf _ -> 1
  PMBranch m -> 1 + pmLen m

probeRust :: ProbeMsg -> On Go Int
probeRust m = call @Rust (pure (pmLen m))

probeJs :: ProbeMsg -> On Go Int
probeJs m = call @JS (pure (pmLen m))

probePhp :: ProbeMsg -> On Go Int
probePhp m = call @PHP (pure (pmLen m))

probeErl :: ProbeMsg -> On Go Int
probeErl m = call @Erlang (pure (pmLen m))

probePy :: ProbeMsg -> On Go Int
probePy m = call @Python (pure (pmLen m))
