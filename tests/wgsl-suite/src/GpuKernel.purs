-- | Pure PureScript compute kernel compiled to WebGPU WGSL by `purwgsl --from-corefn`
-- | directly from octopurs's shared in-memory `mu` compilation.
module GpuKernel
  ( Params
  , Item
  , Mode(..)
  , stepValue
  ) where

import Prelude

data Mode
  = Scale Number
  | Bias Number

type Params =
  { mode :: Mode
  , dt :: Number
  }

type Item =
  { x :: Number
  , y :: Number
  }

stepValue :: Params -> Item -> Item
stepValue params item = case params.mode of
  Scale s ->
    { x: item.x * s + params.dt
    , y: item.y * s - params.dt
    }
  Bias b ->
    { x: item.x + b * params.dt
    , y: item.y + b * params.dt
    }
