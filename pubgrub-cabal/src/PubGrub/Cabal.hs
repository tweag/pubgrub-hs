{-# LANGUAGE TypeFamilies #-}

-- | The PubGrub solver for Cabal packages. Given the releases that exist, the
-- units already installed and what is asked for, a solve answers with a plan,
-- an installed unit or a source release for every package needed, or with a
-- proof in cabal's range syntax that there is none.
--
-- = A solve, end to end
--
-- 1. __What is installed__: 'PubGrub.Cabal.Installed.mkInstalledDb', over the
--    compiler's package database.
-- 2. __What can be built__: a t'PubGrub.Cabal.Provider.ReleaseSource', which
--    lists a package's versions and reads one release.
--    'PubGrub.Cabal.Provider.releaseOf' reduces a parsed @.cabal@ file to the
--    t'PubGrub.Cabal.Provider.Release' it answers with.
-- 3. __What is asked__: one 'request' per target, over a set built with
--    'PubGrub.Cabal.Provider.widenTo', and one
--    'PubGrub.Cabal.Provider.constrainTo' or 'flagConstraint' per constraint.
-- 4. __Solve__: 'PubGrub.Solver.solve' over
--    @v'PubGrub.Provider.Provider' ('PubGrub.Cabal.Provider.mkExpand' …)@.
-- 5. __Read the answer__: 'foldFlags' for a plan, and
--    'PubGrub.Cabal.Report.reportConflict' for the proof behind a
--    'PubGrub.Solver.NoSolution'.
--
-- = What a solve does not cover
--
-- * It reads no index, compiler or package database: all three are arguments.
-- * Build tools and @setup-depends@ are not dependencies in the main solve.
--   They come back in the t'PubGrub.Cabal.Provider.Release', for solves of
--   their own ('PubGrub.Cabal.Provider.Preference').
-- * Test suites and benchmarks count only for the releases reduced with
--   t'PubGrub.Cabal.Flatten.Stanzas' that ask for them.
-- * A package is one variable, so a plan holds one instance of it, whichever
--   component needs it.
-- * A dependency is on a package, not on a component of it:
--   @build-depends: foo:bar@ asks for @foo@ in its range, and nothing checks
--   that the release chosen has a library named @bar@, or a library at all.
-- * An installed unit the offered set admits is chosen before any source
--   release, unless a 'PubGrub.Cabal.Provider.Preference' names one, and the
--   packages of 'PubGrub.Cabal.Installed.nonReinstallablePackages' are never
--   built from source ('PubGrub.Cabal.Provider.mkExpand').
-- * Source releases are tried newest first, and by no other order. A version
--   an index marks as not preferred is tried like any other, unless the
--   t'PubGrub.Cabal.Provider.ReleaseSource' leaves it out.
-- * Manual flags stay at their defaults, and automatic flags are searched only
--   under 'PubGrub.Cabal.Flatten.FlagPackages'.
-- * A release whose @.cabal@ file cannot be read is warned about and left
--   out: see t'PubGrub.Cabal.Provider.ParseError'.
--
-- = The domain
--
-- A variable is a package name or one automatic flag of a package ('Var'). A
-- value is an instance, a pre-installed unit or a source release, or a
-- Boolean, and a set of values is a set of instances or of Booleans
-- ("PubGrub.Cabal.Value"). The facts ('CabalFact') are what a @.cabal@ file
-- states, what this machine rules out and what the request asks for. What the
-- solver learns from the facts is the core's own 'Cause'.
module PubGrub.Cabal
    ( -- * Variables
      Var (..)
    , Flag (..)
    , varPackage
      -- * The request
      -- | What a solve is asked: the seeds 'PubGrub.Solver.solve' takes. Build a
      -- target's set with 'PubGrub.Cabal.Provider.widenTo' and a package
      -- constraint with 'PubGrub.Cabal.Provider.constrainTo'.
    , request
    , flagConstraint
    , constraint
      -- * The answer
    , foldFlags
      -- * Facts
      -- | What a provider states. 'PubGrub.Cabal.Provider.mkExpand' states all
      -- of these itself: they are for writing another provider, and for reading
      -- the leaves of a proof. Facts that differ only in the depender's
      -- releases are merged into one (the 'Domain' instance of 'Var').
    , CabalFact (..)
    , Guard
    , UnbuildableReason (..)
    , fromDependency
    , declaresFlag
    , unbuildable
    , onlyInstalled
    ) where

import           Data.List.NonEmpty                     (NonEmpty)
import qualified Data.List.NonEmpty                     as NE
import           Data.Map.Strict                        (Map)
import qualified Data.Map.Strict                        as Map
import           Data.Set                               (Set)
import qualified Data.Set                               as Set
import qualified Data.Text                              as T
import           Distribution.Types.Flag                (FlagName,
                                                         insertFlagAssignment,
                                                         mkFlagAssignment)
import           Distribution.Types.PackageName         (PackageName)
import           Distribution.Types.PkgconfigDependency (PkgconfigDependency)
import           PubGrub.Cabal.InstanceSet              (Instance (..),
                                                         InstanceSet)
import           PubGrub.Cabal.Pretty                   ()
import           PubGrub.Cabal.Value                    (Resolved (..),
                                                         Value (..), ValueSet,
                                                         boolSet, bothValues,
                                                         flagSet, instanceSet,
                                                         singletonValue)
import           PubGrub.Cabal.Version                  (Version)
import           PubGrub.Incompatibility                (Cause (..),
                                                         Domain (..),
                                                         Incompatibility (..),
                                                         MergeRule (MergeRule),
                                                         fact, seed)
import           PubGrub.Pretty                         (Pretty (..))
import           PubGrub.SetOps                         (SetOps (..))
import           PubGrub.Term                           (Term (..))

-- --------------------------------------------------------------------------
-- Variables
-- --------------------------------------------------------------------------


-- | A flag as a @.cabal@ file declares it: a name and a default. The @manual@
-- marking is not here because a manual flag never reaches the solver: it is
-- resolved at its default when a release is flattened.
--
-- A flag variable is identified by this /declaration/, not by the release that
-- declares it. Two releases that declare @fast@ with the same default share the
-- variable, so a guarded dependency they both carry can be stated once over
-- both, as one incompatibility over adjacent versions; a release that changed
-- the default declares a different flag and gets a variable of its own. At most
-- one release of a package is ever in a plan, so the shared variable is always
-- that release's flag. Carrying the default in the identity lets the provider
-- offer it first from the variable alone, without knowing which release was
-- decided.
data Flag = Flag
    { flagName    :: FlagName
    , flagDefault :: Bool
    }
    deriving (Eq, Ord, Show)

-- | A solver variable.
data Var
    = PackageVar PackageName
    | FlagVar PackageName Flag
      -- ^ an automatic flag of the package, searched alongside its version
    deriving (Eq, Ord, Show)

-- | The package a variable belongs to: itself, or the owner of the flag.
varPackage :: Var -> PackageName
varPackage (PackageVar p) = p
varPackage (FlagVar p _)  = p

instance Pretty Flag where
    pretty = pretty . flagName

-- | @foo@, or @foo:fast@ for a flag. The set a flag term ranges over says on or
-- off; the variable alone only says which flag.
instance Pretty Var where
    pretty (PackageVar p) = pretty p
    pretty (FlagVar p f)  = pretty p <> T.pack ":" <> pretty f

-- --------------------------------------------------------------------------
-- The domain
-- --------------------------------------------------------------------------

-- | The domain of cabal packages: its variables are 'Var', a package or a
-- flag, and that type names the instantiation, as in @t'Incompatibility' Var@.
--
-- Its 'mergeRule' states as one clause the facts that differ only in the
-- depender's releases: two 'fromDependency' facts with the same depender
-- package, guard, dependee and dependee set (equal, not merely overlapping);
-- two 'declaresFlag' facts for the same package and flag; two 'unbuildable'
-- facts for the same package, guard and reasons. The merged clause is over the
-- union of their releases and is rebuilt through the same constructor, so its
-- 'CabalFact' still agrees with its terms.
instance Domain Var where
    type ValueOf Var = Value
    type SetOf Var = ValueSet
    type FactOf Var = CabalFact

    singleton _ = singletonValue

    mergeRule = MergeRule mergeParts mergeBuild

-- --------------------------------------------------------------------------
-- Facts
-- --------------------------------------------------------------------------

-- | The flags a fact holds under, each with the value it needs: a
-- conjunction. Empty for an unconditional fact. Every flag is one of the
-- depender's own.
--
-- Not 'PubGrub.Cabal.Flatten.Guard', the whole condition a @.cabal@ file
-- writes: 'PubGrub.Cabal.Flatten.expandGuard' splits one of those into
-- conjunctions, and each becomes one of these.
type Guard = Map Flag Bool

-- | What a leaf of a cabal proof says. The two seeds are stated as
-- 'Seed's, the rest as 'Fact's; the solver's own leaf — no release in a
-- range — is the core's 'NoValues', and a derived step is its 'Derived'.
data CabalFact
    = CauseRequest PackageName InstanceSet
      -- ^ 'request': the package and the set it was asked for in
    | CauseOnlyInstalled PackageName [Version]
      -- ^ 'onlyInstalled': the package and its installed versions, empty when
      -- it has none
    | CauseUnbuildable PackageName InstanceSet Guard (NonEmpty UnbuildableReason)
      -- ^ 'unbuildable': the releases, the flags it holds under, and the
      -- reasons
    | CauseDependency PackageName InstanceSet Guard (PackageName, InstanceSet)
      -- ^ 'fromDependency': the depender and its releases, the flags it holds
      -- under, and the dependee with its declared set
    | CauseDeclaresFlag PackageName InstanceSet Flag
      -- ^ 'declaresFlag'
    | CauseConstraint Var ValueSet
      -- ^ 'constraint': the variable and the set it is __allowed__, not the
      -- set the clause forbids

-- | Why a release's library cannot be built on this machine: one entry per
-- thing that rules it out, read off the library's @BuildInfo@ at the flag
-- assignment in force. A release can carry several — two missing @pkg-config@
-- modules, say — and the proof names each, which is why the cause holds a
-- non-empty list rather than one reason.
--
-- The @pkg-config@ dependency is kept whole, name and range, so the proof can
-- spell it as the @.cabal@ did.
data UnbuildableReason
    = NotBuildable
      -- ^ the library declares @buildable: False@
    | MissingPkgConfig PkgconfigDependency
      -- ^ a @pkgconfig-depends@ this machine's @pkg-config@ cannot satisfy
    deriving (Eq, Ord, Show)

-- --------------------------------------------------------------------------
-- Constructors
-- --------------------------------------------------------------------------

-- | A seed: what the solve is asked for. It is impossible for @p@ to be
-- /outside/ @s@, which forces @p@ into the plan at an instance in @s@. One per
-- target.
--
-- Build @s@ from a version range with 'PubGrub.Cabal.Provider.widenTo', which
-- puts the installed units in the range into the set.
-- 'PubGrub.Cabal.InstanceSet.sourceInstances' admits source releases only: a
-- request built with it rebuilds a package that is installed, and can never be
-- met for a package that is only ever installed, such as @base@.
request :: PackageName -> InstanceSet -> Incompatibility Var
request p s = seed (CauseRequest p s) (PackageVar p) (Negative (instanceSet s))

-- | A constraint: if @v@ is in the plan at all, its value is in @allowed@. It
-- does not put @v@ in the plan, as a 'request' does: this is
-- @cabal build --constraint@, a @constraints:@ stanza, or a lock entry held at
-- its version.
--
-- @{ v: Positive forbidden }@
--
-- __@forbidden@ must be the complement of @allowed@__ among the values @v@ can
-- take. The clause is built from @forbidden@ alone and the proof quotes
-- @allowed@ alone (\"@v@ is constrained to @allowed@\"), so if the two disagree
-- the proof misreports what was enforced. Both are arguments because a
-- package's values include its installed units, which only an
-- t'PubGrub.Cabal.Installed.InstalledDb' knows.
-- 'PubGrub.Cabal.Provider.constrainTo' computes the complement for a package
-- and 'flagConstraint' for a flag: call those, which are built from this.
constraint :: Var -> ValueSet -> ValueSet -> Incompatibility Var
constraint v allowed forbidden = seed (CauseConstraint v allowed) v (Positive forbidden)

-- | A flag held at a value: @p:f@ is @b@ if it is in play at all. A 'constraint'
-- over the flag's own variable, as a user's @--constraint 'p +f'@ is.
flagConstraint :: PackageName -> Flag -> Bool -> Incompatibility Var
flagConstraint p f b =
    constraint (FlagVar p f) (flagSet (boolSet b)) (flagSet (boolSet (not b)))

-- | A package that is never built from source: only an installed unit of it can
-- be selected.
--
-- @{ p: Positive anySource }@
--
-- @anySource@ must be every source instance of the package,
-- @'PubGrub.Cabal.InstanceSet.sourceInstances' 'PubGrub.VersionSet.fullVersionSet'@:
-- the clause bans exactly the set it is given. The versions are for the proof
-- only, which reads \"base is pinned to 4.21.0.0 (installed)\"; with an empty
-- list it reads \"base is not installed and cannot be built from source\".
--
-- 'PubGrub.Cabal.Provider.mkExpand' states it for the
-- 'PubGrub.Cabal.Installed.nonReinstallablePackages'.
onlyInstalled :: PackageName -> [Version] -> InstanceSet -> Incompatibility Var
onlyInstalled p installed anySource =
    fact (CauseOnlyInstalled p installed) [(PackageVar p, Positive (instanceSet anySource))]

-- | Instances that cannot be built on this machine under the flag values of
-- @guard@, and so may not be selected with them.
--
-- @{ p: Positive instances, f₁: Positive {b₁}, … }@
--
-- An empty guard is the unconditional case: the instances are never selected.
-- Under a guard the ban is on the instances together with those flag values,
-- and they stay selectable under others.
--
-- The reasons are for the proof only. They are stored sorted and without
-- repeats, so the sentence does not give them in the order of the @.cabal@
-- file. Two of these facts merge into one over both sets of instances only
-- when the package, the guard and the reasons are the same (the 'Domain'
-- instance of 'Var'): two runs of releases ruled out for different reasons
-- stay two facts, and the proof never puts one release's missing module on
-- another.
unbuildable :: PackageName -> InstanceSet -> Guard -> NonEmpty UnbuildableReason -> Incompatibility Var
unbuildable p s guard why =
    fact
        (CauseUnbuildable p s guard (NE.nub (NE.sort why)))
        ( (PackageVar p, Positive (instanceSet s))
            : [(FlagVar p f, Positive (flagSet (boolSet b))) | (f, b) <- Map.toList guard]
        )

-- | A dependency: @package@ in @instances@, with each flag of @guard@ at the
-- value it names, requires @dep@ in @depSet@.
--
-- @{ package: Positive instances, f₁: Positive {b₁}, …, dep: Negative depSet }@
--
-- * An empty guard is an unconditional dependency.
-- * A guard is a conjunction. A @.cabal@ condition with an @||@ is several of
--   these facts, one per disjunct ('PubGrub.Cabal.Flatten.expandGuard').
-- * If @depSet@ is empty nothing can satisfy the dependency, and the fact is a
--   ban on @instances@ under the guard.
-- * If @package == dep@, a __self-dependency__, the fact is a ban on the
--   instances outside their own requirement,
--   @{ package: Positive (instances \\ depSet), … }@, and bans nothing when
--   @depSet@ holds them all.
--
-- 'PubGrub.Cabal.Provider.mkExpand' states one for each dependency of the
-- release it chooses, and a self-dependency only when it excludes the release.
fromDependency :: PackageName -> InstanceSet -> Guard -> PackageName -> InstanceSet -> Incompatibility Var
fromDependency pkgName pkgSet guard depName depSet =
    fact
        (CauseDependency pkgName pkgSet guard (depName, depSet))
        ( (PackageVar pkgName, Positive (instanceSet pkgSet))
            : (PackageVar depName, Negative (instanceSet depSet))
            : [(FlagVar pkgName f, Positive (flagSet (boolSet b))) | (f, b) <- Map.toList guard]
        )

-- | A release declares an automatic flag: @package@ in @instances@ requires the
-- flag to have a value, either one.
--
-- @{ package: Positive instances, flag: Negative {False, True} }@
--
-- __This is the only fact that makes the solver decide a flag.__ A flag is
-- decided only while a release that declares it is, and a guarded
-- 'fromDependency' or 'unbuildable' about a release never applies unless this
-- was stated for each flag of its guard: a guard is true only of a flag that
-- has a value. 'PubGrub.Cabal.Provider.mkExpand' states one per automatic flag
-- of the release it chooses.
declaresFlag :: PackageName -> InstanceSet -> Flag -> Incompatibility Var
-- Nothing else derives a positive term for a flag, so a learned clause that
-- mentions it under a wider term about the owner is inert for the owner's
-- other releases.
declaresFlag p s f =
    fact
        (CauseDeclaresFlag p s f)
        [ (PackageVar p, Positive (instanceSet s))
        , (FlagVar p f, Negative (flagSet bothValues))
        ]

-- --------------------------------------------------------------------------
-- Merging
-- --------------------------------------------------------------------------

-- | What has to match for two clauses to be merged.
--
-- Three shapes qualify. A dependency fact ('MergeDep') matches on the depender
-- package, the dependee package, the guard, and the __dependee instance set__,
-- which must be identical rather than merely overlapping. A flag declaration
-- ('MergeDeclares') matches on the package and the flag. An unbuildable fact
-- ('MergeUnbuildable') matches on the package, the guard and the __reasons__:
-- there is no dependee term to agree about, and two of them giving the same
-- reasons under the same flags are the same fact about two runs of releases;
-- merging them is how the adjacent versions of 'unbuildable' are gathered.
-- Merging two runs ruled out for different reasons would put one release's
-- missing module on the other's range in the proof. 'unbuildable' keeps the
-- reasons sorted and without repeats, so their order in the @.cabal@ does not
-- keep two identical facts apart.
--
-- The dependee set is compared with 'Eq', which 'InstanceSet' has lawfully:
-- both of its halves are canonical. The depender term is in no key: it is what
-- the merge grows.
data MergeKey
    = MergeDep PackageName PackageName Guard InstanceSet
      -- ^ a dependency fact merges only with one under the /same/ guard, so
      -- the guard's terms are identical on both sides and the union argument
      -- for merged clauses holds term for term
    | MergeDeclares PackageName Flag
      -- ^ two releases declaring the same flag: one clause over both
    | MergeUnbuildable PackageName Guard (NonEmpty UnbuildableReason)
    deriving (Eq, Ord)

-- | The key and the depender set of a clause that may take part in a merge: a
-- dependency fact, a flag declaration or an unbuildable fact.
--
-- A clause is keyed by its /cause/ rather than by its term map, because the
-- term map may have lost what is needed: 'fromDependency' drops the dependee
-- entry when the dependency is unsatisfiable, and the unit ban that remains does
-- not say which dependee it came from. The cause still names it, so two such
-- clauses about the same dependee merge.
mergeParts :: Incompatibility Var -> Maybe (MergeKey, InstanceSet)
mergeParts i = case incompCause i of
    Fact (CauseDependency p s g (q, depSet)) -> Just (MergeDep p q g depSet, s)
    Fact (CauseDeclaresFlag p s f)           -> Just (MergeDeclares p f, s)
    Fact (CauseUnbuildable p s g why)        -> Just (MergeUnbuildable p g why, s)
    _                                        -> Nothing

-- | The clause of a key over a depender set, rebuilt through the constructor of
-- its kind so that the cause stays a leaf cause with the unioned term: a
-- derived cause would be a proof line the merge exists to remove.
mergeBuild :: MergeKey -> InstanceSet -> Incompatibility Var
mergeBuild (MergeDep p q g depSet) s    = fromDependency p s g q depSet
mergeBuild (MergeDeclares p f) s        = declaresFlag p s f
-- Two unit clauses banning instances of the same package: ¬(p ∈ A) and
-- ¬(p ∈ B) is ¬(p ∈ A∪B), so the union claims nothing new. Slots touch, so for
-- runs of adjacent unbuildable releases the union is one contiguous range, which
-- is what references/pubgrub.md:475 asks to be stated.
mergeBuild (MergeUnbuildable p g why) s = unbuildable p s g why

-- --------------------------------------------------------------------------
-- The answer
-- --------------------------------------------------------------------------

-- | Fold the solver's answer into one entry per package: each decided flag
-- goes into the flag assignment of its owner, which must be a source release.
-- A flag whose owner is not in the answer, or not built from source, is dropped;
-- neither can happen, since a flag is only ever decided under its owner.
foldFlags :: Map Var Value -> Map PackageName Resolved
foldFlags decided = Map.foldrWithKey fold owners decided
  where
    owners =
        Map.fromList
            [ (p, resolved i)
            | (PackageVar p, PackageValue i) <- Map.toList decided
            ]
    resolved (UsePreInstalled pip) = Installed pip
    resolved (BuildSource v)       = Built v (mkFlagAssignment [])
    fold (FlagVar p f) (FlagValue b) = Map.adjust (withFlag f b) p
    fold _ _                         = id
    withFlag f b (Built v fa) = Built v (insertFlagAssignment (flagName f) b fa)
    withFlag _ _ r            = r
