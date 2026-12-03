# pubgrub-cabal

Solves Cabal dependency problems with the [`pubgrub`][pubgrub] solver. Given
the releases that exist, the units already installed and what is asked for, it
answers with a plan, an installed unit or a source release for every package
needed, or with a proof in cabal's range syntax that there is none.

The documentation is in the package's modules; start at `PubGrub.Cabal`.

Of the cabal ecosystem it depends on `Cabal-syntax` only. The Hackage index,
the compiler and the installed database are the caller's to supply.

[pubgrub]: https://hackage.haskell.org/package/pubgrub
