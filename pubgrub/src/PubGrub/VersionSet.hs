{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings  #-}
{-# LANGUAGE TypeFamilies       #-}

-- | Sets of versions as ranges, for a domain whose values are
-- 'PubGrub.Version.Version's: the 'PubGrub.Incompatibility.SetOf' of such a
-- domain, with its 'SetOps' instance.
--
-- A range is built from its bounds and combined with the set operations.
-- Parsing range syntax is the domain's business.
--
-- @
-- >=a          'halfOpenVersionSet' a Nothing
-- >a           'aboveVersionSet' a
-- \<b           'belowVersionSet' (Just b)
-- \<=b          'complementVersionSet' ('aboveVersionSet' b)
-- ==a          'singletonVersionSet' a
-- >=a && \<b    'halfOpenVersionSet' a (Just b)
-- r && s       'intersectionVersionSet' r s
-- r || s       'unionVersionSet' r s
-- @
--
-- Two sets that hold the same versions are equal under 'Eq', however they
-- were built. Versions compare with trailing zeros insignificant
-- ("PubGrub.Version"), so @>=4.13 && \<4.14 || >=4.14.0.0 && \<4.15@ is one
-- range and @>=0.3 && \<0.3.0.0@ is empty.
--
-- A set can remember the spelling its author wrote ('declare'), which
-- 'PubGrub.Pretty.pretty' quotes back in place of the canonical form. The
-- spelling is for display only: 'Eq' and 'Ord' ignore it, and every operation
-- drops it.
module PubGrub.VersionSet (
    -- The constructor is hidden, so that every 'VersionSet' stays canonical.
    VersionSet,

    -- * Building a set
    fullVersionSet,
    emptyVersionSet,
    singletonVersionSet,
    halfOpenVersionSet,
    aboveVersionSet,
    belowVersionSet,

    -- * Combining sets
    -- | The same operations as the 'SetOps' methods, which also give
    -- 'PubGrub.SetOps.difference', 'PubGrub.SetOps.isSubsetOf' and
    -- 'PubGrub.SetOps.isDisjoint'. @<>@ is union.
    unionVersionSet,
    intersectionVersionSet,
    complementVersionSet,

    -- * Asking
    contains,

    -- * The spelling a range was declared with
    declare,
    declared,
    renderVersionSet,

    -- * Against the versions that exist
    fillGaps,
    snapToVersions,

    -- * Taking a set apart
    intervals,
    Cut (..),
    Side (..),
) where

import           Data.List       (intercalate)
import           Data.Maybe      (mapMaybe)
import           Data.Ord        (Down (..), comparing)
import           Data.Set        (Set)
import qualified Data.Set        as Set
import           Data.Text       (Text)
import qualified Data.Text       as T
import           PubGrub.SetOps  (SetOps (..))
import           PubGrub.Version (Version, version0, versionNumbers)


-- | A bound of an interval: a position on the version line just before or just
-- after a version, or above every version.
--
-- 'Ord' is the order of positions: @Cut v Before < Cut v After@, and
-- 'Unbounded', the last constructor on purpose, is above them all.
data Cut
    = Cut Version Side
    | Unbounded
    deriving stock (Eq, Ord, Show)

-- | Which side of its version a t'Cut' falls on. As a lower bound,
-- @Cut v Before@ is @>=v@ and @Cut v After@ is @>v@; as an upper bound,
-- @Cut v Before@ is @\<v@ and @Cut v After@ is @\<=v@.
data Side = Before | After
    deriving stock (Eq, Ord, Show)

-- Inclusive and exclusive bounds are two neighbouring positions, so every
-- operation below is comparisons between cuts, and "does this interval touch
-- that one" is @<=@.

-- | The later of two positions, and the earlier. At the __same__ position — two
-- spellings of one version, since 'Eq' on 'Version' ignores trailing zeros — the
-- shorter spelling is kept. Either denotes the set; the shorter one is what a
-- declared @>=2.0@ was written as, where the release's slot says @2.0.0.0@, and it
-- is what a derived term should print.
laterCut, earlierCut :: Cut -> Cut -> Cut
laterCut a b = case compare a b of
    LT -> b
    GT -> a
    EQ -> shorterCut a b
earlierCut a b = case compare a b of
    LT -> a
    GT -> b
    EQ -> shorterCut a b

shorterCut :: Cut -> Cut -> Cut
shorterCut a@(Cut v _) b@(Cut w _)
    | length (versionNumbers w) < length (versionNumbers v) = b
    | otherwise = a
shorterCut a _ = a

-- | A set as the cut pairs bounding its intervals: sorted, disjoint, and
-- separated by at least one position (that last part is what "non-adjacent"
-- means here, and what every operation below has to preserve).
cutsOf :: VersionSet -> [(Cut, Cut)]
cutsOf = intervals

-- | Back from cut pairs, dropping the empty ones — which is where @>=2 && <2@
-- and friends disappear. An interval is empty exactly when its bounds are the
-- same position or crossed, so canonicalisation is a comparison. The input must
-- already be sorted and non-adjacent; every caller below arranges that.
fromCuts :: [(Cut, Cut)] -> VersionSet
fromCuts cs = VersionSet (filter nonEmpty cs) Nothing
  where
    nonEmpty (Unbounded, _) = False -- a lower bound above every version: empty
    nonEmpty (lo, hi)       = lo < hi

-- | A set of versions: a list of intervals, and the spelling it was declared
-- with, if any. Build one with the functions below; it is canonical, so 'Eq'
-- is equality of sets.
data VersionSet = VersionSet
    { intervals :: [(Cut, Cut)]
    -- ^ The set as its intervals, lowest first, each as its lower and upper
    -- bound. No interval is empty and no two overlap or touch, so equal sets
    -- have equal lists. A lower bound is never 'Unbounded': a set with no lower
    -- bound starts at @Cut 'PubGrub.Version.version0' Before@.
    --
    -- @>=1 && \<2 || ==3@ is
    -- @[(Cut 1 Before, Cut 2 Before), (Cut 3 Before, Cut 3 After)]@, with each
    -- version written as a number.
    , declared  :: Maybe Text
    -- ^ The spelling 'declare' gave this set, and 'Nothing' for a set an
    -- operation produced.
    }
    deriving stock (Show)

instance Eq VersionSet where
    a == b = intervals a == intervals b

-- | Order by how high the set reaches, then by how wide it is, then by the
-- full cut list — the third coordinate is arbitrary and exists only to
-- keep the order total and consistent with 'Eq' (two distinct sets
-- can share a reach and a start: @[1,2) ∪ [3,4)@ and @[1,4)@).
--
-- The empty set has neither reach nor start; @Nothing@ sorts below every
-- @Just@, so it is the minimum.
instance Ord VersionSet where
    compare = comparing sortKey
      where
        sortKey vs =
            ( reachOf vs
            , Down (startOf vs)               -- wider (lower start) ranks higher
            , cutsOf vs
            )

        reachOf vs = case reverse (cutsOf vs) of
            (_, hi) : _ -> Just hi
            []          -> Nothing

        startOf vs = case cutsOf vs of
            (lo, _) : _ -> Just lo
            []          -> Nothing

-- | Tag a set with the spelling its author wrote, which
-- 'PubGrub.Pretty.pretty' then quotes in place of the canonical form: a set
-- declared as @^>=4.13.0.0@ prints as that, and not as
-- @>=4.13.0.0 && \<4.14@.
--
-- The spelling is not checked: the caller vouches that it denotes exactly the
-- set. It is for display only. 'Eq' and 'Ord' ignore it, and every operation
-- answers with an untagged set, so a set an operation produced prints
-- canonically ('renderVersionSet'). Tag a set last, after building it.
declare :: Text -> VersionSet -> VersionSet
declare spelling vs = vs{declared = Just spelling}

-- | The intervals as text: @>=a && <b@ pieces joined by @||@, a one-version
-- interval as @==v@, a lower bound at @0@ left out, every version as @>=0@ and
-- none as @<0@. The 'PubGrub.Pretty.Pretty' instance prefers the 'declared'
-- spelling where there is one, so a range is quoted the way its author wrote
-- it, and uses this otherwise.
renderVersionSet :: VersionSet -> Text
renderVersionSet vs = case map interval (cutsOf vs) of
    [] -> "<0"
    rs -> T.intercalate " || " rs
  where
    interval (Cut v Before, Cut w After) | v == w = "==" <> spell v
    interval (lo, hi) = case (lower lo, upper hi) of
        (Nothing, Nothing) -> ">=0"
        (Just l, Nothing)  -> l
        (Nothing, Just u)  -> u
        (Just l, Just u)   -> l <> " && " <> u

    lower (Cut v Before)
        | v == version0 = Nothing
        | otherwise = Just (">=" <> spell v)
    lower (Cut v After) = Just (">" <> spell v)
    lower Unbounded = Nothing -- unreachable: 'fromCuts' drops such an interval

    upper Unbounded      = Nothing
    upper (Cut w Before) = Just ("<" <> spell w)
    upper (Cut w After)  = Just ("<=" <> spell w)

    spell = T.pack . intercalate "." . map show . versionNumbers

-- | No versions.
emptyVersionSet :: VersionSet
emptyVersionSet = VersionSet [] Nothing

-- | Every version.
fullVersionSet :: VersionSet
fullVersionSet = fromCuts [(Cut version0 Before, Unbounded)]

-- | The set containing exactly one version.
singletonVersionSet :: Version -> VersionSet
singletonVersionSet v = fromCuts [(Cut v Before, Cut v After)]

-- | The half-open interval @[lo, hi)@, that is @>=lo && \<hi@, unbounded above
-- when there is no @hi@. Empty if @hi <= lo@.
--
-- Half-open ranges of neighbouring releases touch, and ranges that touch join
-- under union, where two single versions stay two pieces. "PubGrub.Cookbook"
-- states a provider's facts over such ranges, and says why.
halfOpenVersionSet :: Version -> Maybe Version -> VersionSet
halfOpenVersionSet lo hi = fromCuts [(Cut lo Before, maybe Unbounded (`Cut` Before) hi)]

-- | Everything strictly above @lo@: the set @>lo@.
aboveVersionSet :: Version -> VersionSet
aboveVersionSet lo = fromCuts [(Cut lo After, Unbounded)]

-- | Everything below @hi@, that is @\<hi@, or every version when there is no
-- @hi@. "PubGrub.Cookbook" uses it for a package's first release.
belowVersionSet :: Maybe Version -> VersionSet
belowVersionSet hi = fromCuts [(Cut version0 Before, maybe Unbounded (`Cut` Before) hi)]

-- | Narrow every interval to the versions in @universe@ that it actually
-- contains: each becomes the closed range from its lowest such version to its
-- highest, and intervals holding none are dropped. The result is a __subset__
-- of the input holding the __same__ versions of @universe@, so it means the
-- same to a search only if @universe@ has every version the provider can
-- offer.
--
-- The result is wrong for a proof: a declared @\<4@ comes back as
-- @>=0.1 && \<=3.10.3@, a range nobody wrote. Use it on a set that no
-- explanation will quote.
snapToVersions :: Set Version -> VersionSet -> VersionSet
snapToVersions universe vs = fromCuts (mapMaybe tighten (cutsOf vs))
  where
    -- The universe is a 'Set' so that each interval costs two ordered lookups
    -- and not a pass over every version.
    tighten (lo, hi) = do
        a <- lowest lo
        b <- highest hi
        if a <= b then Just (Cut a Before, Cut b After) else Nothing

    -- The lowest member of the universe at or above the interval's lower bound.
    -- @Before v@ admits @v@ itself, @After v@ does not — the same distinction the
    -- cut makes.
    lowest (Cut v Before) = Set.lookupGE v universe
    lowest (Cut v After)  = Set.lookupGT v universe
    lowest Unbounded      = Nothing  -- a lower bound above every version: empty

    -- And the highest at or below the upper bound, mirrored: an interval ending
    -- @Before w@ excludes @w@, one ending @After w@ includes it.
    highest (Cut w Before) = Set.lookupLT w universe
    highest (Cut w After)  = Set.lookupLE w universe
    highest Unbounded      = Set.lookupMax universe

-- | Fill every gap between two intervals that no member of @universe@
-- occupies: with nothing published in @[1.2, 1.3)@,
-- @>=1.0 && \<1.2 || >=1.3 && \<2@ becomes @>=1.0 && \<2@. Only holes between
-- intervals go; the lowest and the highest bound stay. The result is a
-- __superset__ of the input holding the __same__ members of @universe@.
--
-- The result never carries a 'declared' spelling, even when there was no gap
-- to fill, so use it on a set that nobody wrote.
fillGaps :: Set Version -> VersionSet -> VersionSet
fillGaps universe vs = fromCuts (go (cutsOf vs))
  where
    go ((lo1, hi1) : (lo2, hi2) : rest)
        | occupied hi1 lo2 = (lo1, hi1) : go ((lo2, hi2) : rest)
        | otherwise = go ((lo1, hi2) : rest)
    go is = is

    -- Is some member of the universe strictly between the two cuts? @v@ is, iff
    -- @hi < After v@ and @Before v < lo@; 'above' finds the least @v@ with the
    -- first property, and the second is one comparison.
    occupied hi lo = case above hi of
        Nothing -> False
        Just v  -> Cut v Before < lo
    above (Cut w Before) = Set.lookupGE w universe
    above (Cut w After)  = Set.lookupGT w universe
    above Unbounded      = Nothing

-- | Union. Ranges that touch join: @\<2@ and @>=2@ make every version.
unionVersionSet :: VersionSet -> VersionSet -> VersionSet
-- Merge the two sorted interval lists, joining any that overlap or touch.
-- @<2@ and @>=2@ share no version, yet leaving them as two intervals would
-- break canonicity, and with it 'Eq'. In cut terms both are the position
-- @Before 2@, so the test for "join these" is just @<=@.
unionVersionSet a b = fromCuts (coalesce (merge (cutsOf a) (cutsOf b)))
  where
    merge [] ys = ys
    merge xs [] = xs
    merge (x : xs) (y : ys)
        | fst x < fst y = x : merge xs (y : ys)
        | fst y < fst x = y : merge (x : xs) ys
        | otherwise = (shorterCut (fst x) (fst y), snd x) : merge xs (y : ys)

    coalesce ((lo1, hi1) : (lo2, hi2) : rest)
        | lo2 <= hi1 = coalesce ((lo1, laterCut hi1 hi2) : rest)
    coalesce (i : rest) = i : coalesce rest
    coalesce [] = []

-- | Intersection.
intersectionVersionSet :: VersionSet -> VersionSet -> VersionSet
-- Sweep both lists together, taking the overlap of the pair in hand and
-- advancing whichever interval ends first. Empty overlaps are dropped.
intersectionVersionSet a b = fromCuts (go (cutsOf a) (cutsOf b))
  where
    go [] _ = []
    go _ [] = []
    go xs@((lo1, hi1) : xs') ys@((lo2, hi2) : ys')
        | hi1 <= hi2 = overlap : go xs' ys
        | otherwise = overlap : go xs ys'
      where
        overlap = (laterCut lo1 lo2, earlierCut hi1 hi2)

-- | Every version the set does not hold.
complementVersionSet :: VersionSet -> VersionSet
-- The gaps between the intervals, plus the tails at either end. Consecutive
-- gaps are separated by the non-empty interval that lies between them, so the
-- result is canonical without any coalescing pass.
complementVersionSet vs = fromCuts (go (Cut version0 Before) (cutsOf vs))
  where
    go prev []             = [(prev, Unbounded)]
    go prev ((lo, hi) : rest)
        | hi == Unbounded = [(prev, lo)]
        | otherwise = (prev, lo) : go hi rest

-- | Under union.
instance Semigroup VersionSet where
    (<>) = unionVersionSet

-- | Version sets as a domain's sets.
instance SetOps VersionSet where
    -- 'difference' goes through 'complementVersionSet', which a version set
    -- has because versions have a lowest one and no highest.
    empty = emptyVersionSet
    intersect = intersectionVersionSet
    union = unionVersionSet
    difference a b = intersectionVersionSet a (complementVersionSet b)
    isEmpty = null . intervals
    isSubsetOf = subsetVersionSet
    isDisjoint = disjointVersionSet

-- | @a ⊆ b@: every interval of @a@ lies inside one interval of @b@. One sweep,
-- no set built. Both lists are sorted and their intervals separated by at least
-- one position, so an interval of @b@ that ends at or before the interval of @a@
-- in hand covers none of it and is passed; one that starts after it, or ends
-- before it does, leaves part of it uncovered that no later interval of @b@
-- can reach. The same answer as @isEmpty (a \\ b)@.
subsetVersionSet :: VersionSet -> VersionSet -> Bool
subsetVersionSet a b = go (cutsOf a) (cutsOf b)
  where
    go [] _ = True
    go _ [] = False
    go xs@((lo1, hi1) : xs') ys@((lo2, hi2) : ys')
        | hi2 <= lo1 = go xs ys'
        | lo2 <= lo1 && hi1 <= hi2 = go xs' ys
        | otherwise = False

-- | @a ∩ b = ∅@: no interval of @a@ overlaps one of @b@. Two intervals overlap
-- iff each starts before the other ends, so the sweep drops whichever ends
-- first. The same answer as @isEmpty (a ∩ b)@.
disjointVersionSet :: VersionSet -> VersionSet -> Bool
disjointVersionSet a b = go (cutsOf a) (cutsOf b)
  where
    go [] _ = True
    go _ [] = True
    go xs@((lo1, hi1) : xs') ys@((lo2, hi2) : ys')
        | hi1 <= lo2 = go xs' ys
        | hi2 <= lo1 = go xs ys'
        | otherwise = False

-- | Does the set hold this version?
contains :: VersionSet -> Version -> Bool
-- @v@ lies in an interval iff the interval starts at or before @Before v@ and
-- ends at or after @After v@.
contains vs v = any inside (cutsOf vs)
  where
    inside (lo, hi) = lo <= Cut v Before && Cut v After <= hi
