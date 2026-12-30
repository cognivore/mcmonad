module Main where

import Control.Monad (unless)
import System.Environment (getArgs)
import System.Exit (die, exitFailure)

import MCMonad
import MCMonad.Compat.XMonadContrib (XMonadWrapper(..))
import qualified XMonad.Layout.ThreeColumns as XMonad

main :: IO ()
main = do
    args <- getArgs
    case args of
        ["--recompile"] -> do
            ok <- recompile
            unless ok exitFailure
        _ | "--recompile" `elem` args -> die "Use mcmonad --recompile without other arguments."
        _ -> mcmonad defaultConfig
            { layoutHook = Layout (XW (XMonad.ThreeColMid 1 0.03 (1/3))
                               ||| Tall 1 0.03 0.5
                               ||| Full)
            }
