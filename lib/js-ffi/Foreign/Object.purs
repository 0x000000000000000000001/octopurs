module Foreign.Object
  ( Object
  , empty
  , isEmpty
  , size
  , singleton
  , insert
  , lookup
  , toUnfoldable
  , toAscUnfoldable
  , fromFoldable
  , fromFoldableWith
  , fromFoldableWithIndex
  , fromHomogeneous
  , delete
  , pop
  , member
  , alter
  , update
  , mapWithKey
  , filterWithKey
  , filterKeys
  , filter
  , keys
  , values
  , union
  , unionWith
  , unions
  , isSubmap
  , fold
  , foldMap
  , foldM
  , foldMaybe
  , all
  , thawST
  , freezeST
  , runST
  , toArrayWithKey
  ) where

import Prelude

import Control.Monad.ST (ST)
import Control.Monad.ST as ST
import Data.Array as A
import Data.Eq (class Eq1)
import Data.Foldable (class Foldable, foldl, foldr, for_)
import Data.FoldableWithIndex (class FoldableWithIndex, forWithIndex_)
import Data.Function.Uncurried (Fn2, runFn2, Fn4, runFn4)
import Data.FunctorWithIndex (class FunctorWithIndex)
import Data.Maybe (Maybe(..), maybe, fromMaybe)
import Data.Traversable (class Traversable, traverse)
import Data.TraversableWithIndex (class TraversableWithIndex, traverseWithIndex)
import Data.Tuple (Tuple(..), fst, uncurry)
import Data.Unfoldable (class Unfoldable)
import Foreign.Object.ST (STObject)
import Foreign.Object.ST as OST
import Type.Row.Homogeneous (class Homogeneous)
import Unsafe.Coerce (unsafeCoerce)

foreign import data Object :: Type -> Type

type role Object representational

foreign import _copySTObj :: forall a b r. a -> ST r b
foreign import _newObj :: forall a r. ST r (STObject r a)
foreign import _pokeObj :: forall a r. String -> a -> STObject r a -> ST r (STObject r a)
foreign import _deleteObj :: forall a r. String -> STObject r a -> ST r (STObject r a)

thawST :: forall a r. Object a -> ST r (STObject r a)
thawST = _copySTObj

freezeST :: forall a r. STObject r a -> ST r (Object a)
freezeST = _copySTObj

foreign import runST :: forall a. (forall r. ST r (STObject r a)) -> Object a

mutate :: forall a b. (forall r. STObject r a -> ST r b) -> Object a -> Object a
mutate f m = runST do
  s <- thawST m
  _ <- f s
  pure s

foreign import _fmapObject :: forall a b. Fn2 (Object a) (a -> b) (Object b)

instance functorObject :: Functor Object where
  map f m = runFn2 _fmapObject m f

instance functorWithIndexObject :: FunctorWithIndex String Object where
  mapWithIndex = mapWithKey

foreign import _foldM :: forall a m z. (m -> (z -> m) -> m) -> (z -> String -> a -> m) -> m -> Object a -> m

fold :: forall a z. (z -> String -> a -> z) -> z -> Object a -> z
fold = _foldM ((#))

foldMap :: forall a m. Monoid m => (String -> a -> m) -> Object a -> m
foldMap f = fold (\acc k v -> acc <> f k v) mempty

foldM :: forall a m z. Monad m => (z -> String -> a -> m z) -> z -> Object a -> m z
foldM f z = _foldM bind f (pure z)

instance foldableObject :: Foldable Object where
  foldl f = fold (\z _ -> f z)
  foldr f z m = foldr f z (values m)
  foldMap f = foldMap (const f)

instance foldableWithIndexObject :: FoldableWithIndex String Object where
  foldlWithIndex f = fold (flip f)
  foldrWithIndex f z m = foldr (uncurry f) z (toArrayWithKey Tuple m)
  foldMapWithIndex = foldMap

instance traversableObject :: Traversable Object where
  traverse = traverseWithIndex <<< const
  sequence = traverse identity

instance traversableWithIndexObject :: TraversableWithIndex String Object where
  traverseWithIndex f ms =
    fold (\acc k v -> flip (insert k) <$> acc <*> f k v) (pure empty) ms

foreign import _foldSCObject :: forall a z. Fn4 (Object a) z (z -> String -> a -> Maybe z) (forall b. b -> Maybe b -> b) z

foldMaybe :: forall a z. (z -> String -> a -> Maybe z) -> z -> Object a -> z
foldMaybe f z m = runFn4 _foldSCObject m z f fromMaybe

foreign import all :: forall a. (String -> a -> Boolean) -> Object a -> Boolean

instance eqObject :: Eq a => Eq (Object a) where
  eq m1 m2 = (isSubmap m1 m2) && (isSubmap m2 m1)

instance eq1Object :: Eq1 Object where
  eq1 = eq

toAscArray :: forall v. Object v -> Array (Tuple String v)
toAscArray = toAscUnfoldable

instance ordObject :: Ord a => Ord (Object a) where
  compare m1 m2 = compare (toAscArray m1) (toAscArray m2)

instance showObject :: Show a => Show (Object a) where
  show m = "(fromFoldable " <> show (toArray m) <> ")"

foreign import empty :: forall a. Object a

isSubmap :: forall a. Eq a => Object a -> Object a -> Boolean
isSubmap m1 m2 = all f m1 where
  f k v = runFn4 _lookup false ((==) v) k m2

isEmpty :: forall a. Object a -> Boolean
isEmpty = all (\_ _ -> false)

foreign import size :: forall a. Object a -> Int

singleton :: forall a. String -> a -> Object a
singleton k v = runST (_pokeObj k v =<< _newObj)

foreign import _lookup :: forall a z. Fn4 z (a -> z) String (Object a) z

lookup :: forall a. String -> Object a -> Maybe a
lookup = runFn4 _lookup Nothing Just

member :: forall a. String -> Object a -> Boolean
member = runFn4 _lookup false (const true)

insert :: forall a. String -> a -> Object a -> Object a
insert k v = mutate (_pokeObj k v)

delete :: forall a. String -> Object a -> Object a
delete k = mutate (_deleteObj k)

pop :: forall a. String -> Object a -> Maybe (Tuple a (Object a))
pop k m = lookup k m <#> \a -> Tuple a (delete k m)

alter :: forall a. (Maybe a -> Maybe a) -> String -> Object a -> Object a
alter f k m = case f (k `lookup` m) of
  Nothing -> delete k m
  Just v -> insert k v m

update :: forall a. (a -> Maybe a) -> String -> Object a -> Object a
update f k m = alter (maybe Nothing f) k m

fromFoldable :: forall f a. Foldable f => f (Tuple String a) -> Object a
fromFoldable l = runST do
  s <- _newObj
  ST.foreach (A.fromFoldable l) \(Tuple k v) -> void $ _pokeObj k v s
  pure s

fromFoldableWithIndex :: forall f a. FoldableWithIndex String f => f a -> Object a
fromFoldableWithIndex l = runST do
  s <- _newObj
  forWithIndex_ l \k v -> _pokeObj k v s
  pure s

foreign import _lookupST :: forall a r z. Fn4 z (a -> z) String (STObject r a) (ST r z)

fromFoldableWith :: forall f a. Foldable f => (a -> a -> a) -> f (Tuple String a) -> Object a
fromFoldableWith f l = runST (do
  s <- _newObj
  for_ l (\(Tuple k v) -> runFn4 _lookupST v (f v) k s >>= \v' -> _pokeObj k v' s)
  pure s)

fromHomogeneous :: forall r a. Homogeneous r a => { | r } -> Object a
fromHomogeneous = unsafeCoerce

foreign import toArrayWithKey :: forall a b . (String -> a -> b) -> Object a -> Array b

toUnfoldable :: forall f a. Unfoldable f => Object a -> f (Tuple String a)
toUnfoldable = A.toUnfoldable <<< toArrayWithKey Tuple

toAscUnfoldable :: forall f a. Unfoldable f => Object a -> f (Tuple String a)
toAscUnfoldable = A.toUnfoldable <<< A.sortWith fst <<< toArrayWithKey Tuple

toArray :: forall a. Object a -> Array (Tuple String a)
toArray = toArrayWithKey Tuple

foreign import keys :: forall a. Object a -> Array String

values :: forall a. Object a -> Array a
values = toArrayWithKey (\_ v -> v)

union :: forall a. Object a -> Object a -> Object a
union m = mutate (\s -> foldM (\s' k v -> _pokeObj k v s') s m)

unionWith :: forall a. (a -> a -> a) -> Object a -> Object a -> Object a
unionWith f m1 m2 =
  mutate (\s1 -> foldM (\s2 k v1 -> _pokeObj k (runFn4 _lookup v1 (\v2 -> f v1 v2) k m2) s2) s1 m1) m2

unions :: forall f a. Foldable f => f (Object a) -> Object a
unions = foldl union empty

foreign import _mapWithKey :: forall a b. Fn2 (Object a) (String -> a -> b) (Object b)

mapWithKey :: forall a b. (String -> a -> b) -> Object a -> Object b
mapWithKey f m = runFn2 _mapWithKey m f

instance semigroupObject :: (Semigroup a) => Semigroup (Object a) where
  append = unionWith (<>)

instance monoidObject :: (Semigroup a) => Monoid (Object a) where
  mempty = empty

filterWithKey :: forall a. (String -> a -> Boolean) -> Object a -> Object a
filterWithKey predicate m = runST go
  where
  go :: forall r. ST r (STObject r a)
  go = do
    m' <- _newObj
    foldM step m' m
    where
      step acc k v = if predicate k v then _pokeObj k v acc else pure acc

filterKeys :: (String -> Boolean) -> Object ~> Object
filterKeys predicate = filterWithKey $ const <<< predicate

filter :: forall a. (a -> Boolean) -> Object a -> Object a
filter predicate = filterWithKey $ const predicate
