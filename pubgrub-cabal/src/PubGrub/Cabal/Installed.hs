-- | What is installed: the units a solve may use as they are.
--
-- Build an t'InstalledDb' with 'mkInstalledDb', one t'InstalledPkg' per unit, and
-- pass __the same one__ to 'PubGrub.Cabal.Provider.mkExpand',
-- 'PubGrub.Cabal.Provider.widenTo' and 'PubGrub.Cabal.Provider.constrainTo':
-- a unit that a request's set holds and the provider's db does not is never
-- offered. The rest of the module is what the provider reads of the db.
module PubGrub.Cabal.Installed
    ( -- * Saying what is installed
      InstalledPkg (..)
    , InstalledDb (..)
    , mkInstalledDb
      -- * What the provider reads of it
    , installedInstancesOf
    , toPreInstalled
    , InstalledEdge (..)
    , closureEdges
      -- * Packages never built from source
    , nonReinstallablePackages
    , isNonReinstallable
    ) where


import           Data.Function                  (on)
import           Data.List                      (nubBy)
import           Data.Map.Strict                (Map)
import qualified Data.Map.Strict                as Map
import           Data.Set                       (Set)
import qualified Data.Set                       as Set
import           Distribution.Types.PackageName (PackageName, mkPackageName)
import           Distribution.Types.UnitId      (UnitId)
import           Distribution.Version           (Version)
import           PubGrub.Cabal.InstanceSet      (Instance (..))
import           PubGrub.Cabal.PreInstalled     (PreInstalledPackage (..))
import           PubGrub.Cabal.Version          (fromCabalVersion)

-- | One installed unit, reduced to what the solver models: its id, name, version
-- and direct dependencies. The compiler's own 'Version' type, since it is the
-- db's spelling; 'toPreInstalled' converts.
data InstalledPkg = InstalledPkg
    { ipUnitId  :: UnitId
    , ipName    :: PackageName
    , ipVersion :: Version
    , ipDepends :: [UnitId]
    }
    deriving (Eq, Show)

-- | The installed units, indexed by unit id and by package name.
data InstalledDb = InstalledDb
    { idbById   :: Map UnitId InstalledPkg
    , idbByName :: Map PackageName [InstalledPkg]
    }

-- | Index a list of units. Three things about the list decide what a solve
-- does:
--
-- * __It must be closed under 'ipDepends'.__ A unit id that no entry has
--   contributes no dependency, silently, so a unit chosen from a partial list
--   is planned without it. A compiler's global package db read whole is
--   closed.
-- * __A unit in it is offered before any source release__ of its package,
--   where the set still admits it, unless a
--   'PubGrub.Cabal.Provider.Preference' names a release
--   ('PubGrub.Cabal.Provider.mkExpand').
-- * __The 'nonReinstallablePackages' have to be in it.__ They are never built
--   from source, so a solve that needs @base@ and finds none here fails, and
--   its proof says \"base is not installed and cannot be built from source\".
--
-- A unit id listed more than once keeps its last entry, in both indexes.
mkInstalledDb :: [InstalledPkg] -> InstalledDb
mkInstalledDb pkgs =
    InstalledDb
        { idbById = byId
        , idbByName = Map.fromListWith (++) [(ipName p, [p]) | p <- lastOfEach]
        }
  where
    byId = Map.fromList [(ipUnitId p, p) | p <- pkgs]
    -- In input order, so that the by-name lists keep the order they had.
    lastOfEach = reverse (go Set.empty (reverse pkgs))
    go _ [] = []
    go seen (p : ps)
        | Set.member (ipUnitId p) seen = go seen ps
        | otherwise = p : go (Set.insert (ipUnitId p) seen) ps

-- | The unit as the solver's value, in the solver's version type.
toPreInstalled :: InstalledPkg -> PreInstalledPackage
toPreInstalled p =
    PreInstalledPackage
        { pipUnitId = ipUnitId p
        , pipVersion = fromCabalVersion (ipVersion p)
        , pipDependencies = ipDepends p
        }

-- | Every installed unit of a package, as a 'UsePreInstalled' instance.
installedInstancesOf :: InstalledDb -> PackageName -> [Instance]
installedInstancesOf db p =
    [UsePreInstalled (toPreInstalled u) | u <- Map.findWithDefault [] p (idbByName db)]

-- --------------------------------------------------------------------------
-- The unit graph
-- --------------------------------------------------------------------------

-- | One dependency edge between installed units. Both ends carry the package
-- name that names them as solver variables, since that is what an
-- incompatibility is keyed by.
data InstalledEdge = InstalledEdge
    { ieFrom :: (PackageName, PreInstalledPackage)
    , ieTo   :: (PackageName, PreInstalledPackage)
    }
    deriving (Eq, Show)

-- | Every dependency edge among a unit and all it depends on, directly or
-- not: what choosing the unit commits a plan to.
--
-- * Each edge names its /own/ depender, not the unit the walk started from, so
--   every edge is a direct dependency.
-- * An edge between two units of one package is dropped, a unit depending on
--   itself included: both ends are one solver variable, and the fact would ban
--   the unit just chosen.
-- * A 'UnitId' absent from the db contributes no edge ('mkInstalledDb').
-- * The order is deterministic: depth first, in the order 'ipDepends' lists
--   them, each unit expanded once, so a cycle ends.
closureEdges :: InstalledDb -> UnitId -> [InstalledEdge]
closureEdges db root = go (Set.singleton root) (lookupUnit root)
  where
    go :: Set UnitId -> [InstalledPkg] -> [InstalledEdge]
    go _ [] = []
    go seen (u : queued) =
        let deps = nubBy ((==) `on` ipUnitId) (concatMap lookupUnit (ipDepends u))
            (seen', fresh) = foldl' enqueue (seen, []) deps
         in [ InstalledEdge (named u) (named d)
            | d <- deps
            , ipName d /= ipName u
            ]
                ++ go seen' (reverse fresh ++ queued)

    enqueue (seen, acc) d
        | Set.member (ipUnitId d) seen = (seen, acc)
        | otherwise                    = (Set.insert (ipUnitId d) seen, d : acc)

    lookupUnit uid = maybe [] pure (Map.lookup uid (idbById db))
    named u = (ipName u, toPreInstalled u)

-- | Packages that may only ever come from the installed db, never be built from a
-- Hackage release.
--
-- Not a preference — an impossibility. These are tied to the compiler that produced
-- them: they override their unit id, or define wired-in declarations, or have no
-- buildable source distribution (cabal's own reasons). Planning to build one is
-- planning something that cannot happen.
--
-- Cabal's own list, verbatim, so a plan made here never builds a package cabal
-- would refuse to build. The provider reads it through 'isNonReinstallable'.
--
-- Deliberately a list of names rather than a derivation. How cabal decides
-- reinstallability is itself in flux, so anything cleverer would be tracking a moving
-- target; a snapshot that is obviously a snapshot is easier to check and to update.
-- Note @rts@ is /not/ on cabal's list even though it is equally unbuildable — kept
-- faithful rather than corrected, so that a plan made here and one made by
-- cabal agree on what may be built.
nonReinstallablePackages :: Set PackageName
nonReinstallablePackages =
    Set.fromList
        (map
            mkPackageName
            [ "base"
            , "ghc-bignum"
            , "ghc-internal"
            , "ghc-prim"
            , "ghc"
            , "integer-gmp"
            , "integer-simple"
            , "template-haskell"
            ])

-- | Is the package on the list of those that can only come from the compiler's
-- installed set?
isNonReinstallable :: PackageName -> Bool
isNonReinstallable = (`Set.member` nonReinstallablePackages)
