-- | For writing a rule of your own for
-- 'PubGrub.Cabal.Report.cabalFormatter'; printing a failure needs nothing
-- here. A rule is written in the vocabulary of "PubGrub.Derivation", most of
-- which is re-exported below. This module adds the cabal domain's views of a
-- leaf (a request, a hole, an unconditional dependency) and the operations on
-- terms that a rule's guard uses. For a fact with no view here (a guarded
-- dependency, an unbuildable release, an installed-only package), match on
-- 'PubGrub.Derivation.asFact'.
--
-- Nothing here renders text or changes the tree. A view answers with what the
-- tree holds, and the walker reads each line's conclusion from the step
-- itself, so a rule cannot alter a conclusion. The premise it writes and the
-- steps it skips are its own claim: its guard is what makes that claim true,
-- and a rule with too weak a guard prints a proof that does not follow.
module PubGrub.Cabal.Report.Rule
    ( -- * Views of an external fact
      asRequest
    , asHole
    , asDependency
      -- * Terms and sets, for guards
    , positive
    , negative
    , unions
    , sameTerm
    , sameTerms
    , mergeFacts
      -- * Re-exported from "PubGrub.Derivation"
    , Rule
    , firstOf
    , symmetric
    , isDerived
    , derivedFrom
    , bothExternal
    , bothDerived
    , chainStep
    , externals
    , everywhere
    , nearestRoot
    , runWhile
    ) where

import           Data.Map.Strict                (Map)
import qualified Data.Map.Strict                as Map
import           Distribution.Types.PackageName (PackageName)
import           PubGrub.Cabal                  (CabalFact (..), Var (..))
import           PubGrub.Cabal.InstanceSet      (InstanceSet)
import           PubGrub.Cabal.Value            (ValueSet (..))
import           PubGrub.Derivation
import           PubGrub.Incompatibility        (Incompatibility (..))
import           PubGrub.SetOps                 (SetOps (union))
import           PubGrub.Term                   (Term (..))

-- --------------------------------------------------------------------------
-- Views of an external fact
-- --------------------------------------------------------------------------

-- | A seed: the package and the range it was requested in.
asRequest :: Rule (Incompatibility Var) (PackageName, InstanceSet)
asRequest c = case asSeed c of
    Just (CauseRequest p s) -> Just (p, s)
    _                       -> Nothing

-- | A hole: a range the solver found to hold no releases.
asHole :: Rule (Incompatibility Var) (PackageName, InstanceSet)
asHole c = case asNoValues c of
    Just (PackageVar p, s) -> Just (p, vsInstances s)
    _                      -> Nothing

-- | An /unconditional/ dependency fact whose dependee term survived, as
-- @(depender, its range, dependee, its range)@. A fact under a flag guard is not
-- this view: every rule built on it reads the fact as "p in S depends on q in
-- R", which a guarded fact does not say, and such facts are rendered from their
-- cause instead. 'PubGrub.Cabal.fromDependency' drops the dependee
-- term when the dependency is unsatisfiable, and then there is no \"depends on\"
-- left to render: the clause is a bare ban on the depender and reads as one.
asDependency :: Rule (Incompatibility Var) (PackageName, InstanceSet, PackageName, InstanceSet)
asDependency c = case asFact c of
    Just (CauseDependency p s g (q, r))
        | q /= p, Map.null g, Map.member (PackageVar q) (incompTerms c) -> Just (p, s, q, r)
    _ -> Nothing

-- --------------------------------------------------------------------------
-- Views of terms
-- --------------------------------------------------------------------------

-- | The set of a positive term; nothing for a negative one.
positive :: Term a -> Maybe a
positive (Positive s) = Just s
positive _            = Nothing

-- | The set of a negative term; nothing for a positive one.
negative :: Term a -> Maybe a
negative (Negative s) = Just s
negative _            = Nothing

-- | The union of every set in the list, joined from the right in the order
-- given; nothing for an empty list.
unions :: [InstanceSet] -> Maybe InstanceSet
unions []       = Nothing
unions (s : ss) = Just (go s ss)
  where
    go x []       = x
    go x (y : ys) = x `union` go y ys

-- | Two terms of the same polarity over the same set. 'InstanceSet' is
-- canonical, so equality is the semantic test.
sameTerm :: Term ValueSet -> Term ValueSet -> Bool
sameTerm = (==)

-- | Two term maps naming the same variables, term for term the same.
sameTerms :: Map Var (Term ValueSet) -> Map Var (Term ValueSet) -> Bool
sameTerms = (==)

-- | The facts of a run as one term map: every set unioned, polarity kept. A
-- package that is a depender in one fact and a dependee in another has no
-- merged term, and refusing to merge those is what keeps the union argument of
-- the widening rule honest — it holds for a run with /one/ depender and nothing
-- else.
mergeFacts :: [Incompatibility Var] -> Maybe (Map Var (Term ValueSet))
mergeFacts = foldr step (Just Map.empty)
  where
    step f acc = acc >>= combineWith sameWay (incompTerms f)
    sameWay (Positive x) (Positive y) = Just (Positive (x `union` y))
    sameWay (Negative x) (Negative y) = Just (Negative (x `union` y))
    sameWay _ _                       = Nothing

-- | Combine two term maps variable by variable, keeping the terms only one of
-- them names and failing the whole map where @f@ fails on a shared one.
combineWith
    :: (Term ValueSet -> Term ValueSet -> Maybe (Term ValueSet))
    -> Map Var (Term ValueSet)
    -> Map Var (Term ValueSet)
    -> Maybe (Map Var (Term ValueSet))
combineWith f a b = sequenceA (Map.unionWith comb (Just <$> a) (Just <$> b))
  where
    comb mx my = do
        x <- mx
        y <- my
        f x y
