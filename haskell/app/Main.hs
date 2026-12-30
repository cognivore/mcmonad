module Main where

import Control.Monad (unless)
import System.Environment (getArgs)
import System.Exit (die, exitFailure)

import MCMonad
import MCMonad.Compat.XMonadContrib (XMonadWrapper(..))
import MCMonad.System (recompileOrFallback)
import qualified XMonad.Layout.ThreeColumns as XMonad

main :: IO ()
main = do
    args <- getArgs
    let check action = action >>= \ok -> unless ok exitFailure
    case args of
        ["--recompile"] -> check recompile
        ["--recompile", "--fallback"] -> check recompileOrFallback
        _ | any (`elem` args) ["--recompile", "--fallback"] ->
            die "Use mcmonad --recompile or mcmonad --recompile --fallback."
        _ -> mcmonad defaultConfig
            { layoutHook = Layout (XW (XMonad.ThreeColMid 1 0.03 (1/3))
                               ||| Tall 1 0.03 0.5
                               ||| Full)
            }
