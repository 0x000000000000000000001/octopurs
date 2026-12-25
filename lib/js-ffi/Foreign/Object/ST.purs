module Foreign.Object.ST
  ( STObject
  , new
  , peek
  , poke
  , delete
  , newImpl
  , pokeImpl
  , deleteImpl
  ) where

import Control.Monad.ST (ST, Region)
import Data.Maybe (Maybe(..))

foreign import data STObject :: Region -> Type -> Type

type role STObject nominal representational

foreign import newImpl :: forall a r. ST r (STObject r a)

new :: forall a r. ST r (STObject r a)
new = newImpl

peek :: forall a r. String -> STObject r a -> ST r (Maybe a)
peek = peekImpl Just Nothing

foreign import peekImpl :: forall a b r. (a -> b) -> b -> String -> STObject r a -> ST r b

foreign import pokeImpl :: forall a r. String -> a -> STObject r a -> ST r (STObject r a)

poke :: forall a r. String -> a -> STObject r a -> ST r (STObject r a)
poke = pokeImpl

foreign import deleteImpl :: forall a r. String -> STObject r a -> ST r (STObject r a)

delete :: forall a r. String -> STObject r a -> ST r (STObject r a)
delete = deleteImpl
