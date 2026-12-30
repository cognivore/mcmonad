module Main where

import MCMonad.Runtime (launch, minimalConfig, noExtensions)

main :: IO ()
main = launch noExtensions minimalConfig
