{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}

-- | Interpret the checked Lean examples through the actual StackSet adapter.
-- Compare lists as multisets so a duplicate write remains observable.
module Main where

import Control.Monad (unless)
import Data.Aeson (FromJSON, eitherDecodeStrict')
import qualified Data.ByteString.Char8 as BS
import Data.Functor.Identity (Identity(..))
import Data.List (sort)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Word (Word32)
import GHC.Generics (Generic)
import qualified MCMonad.Kernel as K
import System.Environment (getArgs)
import System.IO (Handle, IOMode(ReadMode), hIsEOF, withFile)
import qualified XMonad.StackSet as W

data Screen = Screen {stack :: [Word32], reply :: Maybe [Word32]}
    deriving (Generic, FromJSON, Show)

data Example = Example
    { first :: Screen, second :: Screen, hidden :: [Word32]
    , floating :: [Word32], native :: [Word32], previous :: [Word32]
    , changed :: Bool, sticky :: [Word32]
    , frames :: [Word32], parked :: [Word32]
    } deriving (Generic, FromJSON, Show)

type Layout = Maybe [Word32]

-- Give every window the same pid. Only its WindowServer number distinguishes it.
window :: Word32 -> K.WindowRef
window i = K.WindowRef i 42

display :: Int -> Screen -> W.Screen String Layout K.WindowRef K.ScreenId K.ScreenDetail
display i (Screen members layout) = W.Screen workspace (K.S i) (K.SD area)
  where
    workspace = W.Workspace (show i) layout (W.differentiate (map window members))
    area = K.Rectangle (fromIntegral i * 800) 0 800 600

plan :: Example -> Either K.Problem (K.Plan Layout)
plan ex = runIdentity . K.project arrange <$> K.transition (const new) snapshot
  where
    old = W.StackSet (display 0 (Screen (previous ex) Nothing)) [] [] Map.empty
    new = W.StackSet (display 0 (first ex)) [display 1 (second ex)] [background] floats
    background = W.Workspace "hidden" Nothing (W.differentiate (map window (hidden ex)))
    floats = Map.fromList [(window i, W.RationalRect 0 0 1 1) | i <- floating ex]
    saved = Map.fromList [(window i, K.Rectangle 4 5 6 7) | i <- native ex]
    mapped | changed ex = Set.empty
           | otherwise = Set.fromList (map window (stack (first ex) ++ stack (second ex)))
    snapshot = K.Snapshot old mapped (Set.fromList (map window (sticky ex))) saved Set.empty
    arrange workspace area = Identity (render <$> W.layout workspace)
      where render ids = ([(window i, area) | i <- ids], Nothing)

compareCases :: Handle -> Int -> IO Int
compareCases input n = do
    done <- hIsEOF input
    if done then pure n else do
        row <- BS.hGetLine input
        ex <- either (fail . (("Invalid Lean example " ++ show n ++ ". ") ++)) pure
                     (eitherDecodeStrict' row)
        actual <- either (fail . K.explainProblem) pure (plan ex)
        let observed = (sort (map (K.wrWindowId . fst) (K.assignments (K.frames actual))),
                        sort (map K.wrWindowId (K.park actual)))
            expected = (sort (frames ex), sort (parked ex))
        unless (expected == observed) $
            fail ("Frame or park owners differ in example " ++ show n ++ ". Expected "
                ++ show expected ++ ", got " ++ show observed ++ " for " ++ show ex)
        compareCases input (n + 1)

main :: IO ()
main = do
    args <- getArgs
    case args of
        [examples, receipt] -> do
            count <- withFile examples ReadMode (\input -> compareCases input 0)
            unless (count == 17280) $
                fail ("Expected the full 17,280 projection cases. Read " ++ show count ++ ".")
            let passed = "Haskell and Lean agree on frame and park owners in " ++ show count ++ " examples."
            putStrLn passed
            writeFile receipt (passed ++ "\n")
        _ -> fail "Pass the Lean examples file and a path for the check result."
