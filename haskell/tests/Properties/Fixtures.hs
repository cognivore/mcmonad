-- | Generators and display fixtures shared by the property suites.
module Properties.Fixtures
    ( TestStackSet, genStackSet, genWindow, genScreenDetail
    , forWindowAndStack, forWindows, invariant, freshWindow
    , mkWindowInfo, originBase, twoScreens, leftFrame, rightFrame, twoScreenSet
    , threeScreens, tags9, fixture3
    ) where

import Control.Monad (foldM)
import Data.Int (Int32)
import qualified Data.List as L
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Time.Clock (UTCTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import Data.Word (Word32)
import MCMonad.Core (WindowRef(..), ScreenId(..), ScreenDetail(..), Rectangle(..))
import MCMonad.IPC (WindowInfo(..))
import Test.QuickCheck
import qualified XMonad.StackSet as W

type TestStackSet = W.StackSet String Int WindowRef ScreenId ScreenDetail

-- The unconstrained generator exercises unknown windows and stale owners.
-- Managed windows in a StackSet have distinct, positive WindowServer ids.
genWindow :: Gen WindowRef
genWindow = WindowRef <$> arbitrary <*> arbitrary

genScreenDetail :: Gen ScreenDetail
genScreenDetail = SD <$> (Rectangle <$> arbitrary <*> arbitrary
                                    <*> (abs <$> arbitrary) <*> (abs <$> arbitrary))

genStackSet :: Gen TestStackSet
genStackSet = do
    numWS <- chooseInt (1, 20)
    numSc <- chooseInt (1, min numWS 4)
    numWin <- chooseInt (0, 40)
    let tags = map show [1..numWS]
    wins <- vectorOf numWin (WindowRef <$> choose (1, 10000) <*> choose (1, 1000))
    let uniqueWins = L.nubBy (\a b -> wrWindowId a == wrWindowId b) wins
        insert ss w = do
            tag <- elements tags
            pure (W.insertUp w (W.view tag ss))
    details <- vectorOf numSc genScreenDetail
    ss <- foldM insert (W.new 0 tags details) uniqueWins
    -- Insertion alone always leaves the master focused.
    elements [ss, W.focusDown ss, W.focusUp ss]

forWindowAndStack :: Testable p => (WindowRef -> TestStackSet -> p) -> Property
forWindowAndStack check = forAll genWindow $ \w -> forAll genStackSet (check w)

forWindows :: Testable p => ([WindowRef] -> p) -> Property
forWindows = forAllShrink (listOf genWindow) (shrinkList (const []))

invariant :: TestStackSet -> Bool
invariant ss =
    -- W.allWindows already removes duplicates. Inspect every raw zipper,
    -- including both sides of its focus and all hidden workspaces.
    let ids = [ wrWindowId w | wsp <- W.workspaces ss, w <- W.integrate' (W.stack wsp) ]
    in length ids == Set.size (Set.fromList ids)

-- A WindowServer number is unique even across PID changes. Generate only
-- plausible fresh insertions here. The kernel checks collisions separately.
freshWindow :: WindowRef -> TestStackSet -> Bool
freshWindow w x = wrWindowId w `notElem` map wrWindowId (W.allWindows x)

mkWindowInfo :: Word32 -> Int32 -> WindowInfo
mkWindowInfo wid pid = WindowInfo
    { wiWindowId            = wid
    , wiPid                 = pid
    , wiTitle               = Nothing
    , wiAppName             = Nothing
    , wiBundleId            = Nothing
    , wiSubrole             = Nothing
    , wiIsDialog            = False
    , wiIsFixedSize         = False
    , wiHasCloseButton      = True
    , wiHasFullscreenButton = True
    , wiFrame               = Rectangle 0 0 100 100
    }

originBase :: UTCTime
originBase = posixSecondsToUTCTime 1700000000

twoScreens :: [(ScreenId, ScreenDetail)]
twoScreens =
    [ (S 0, SD (Rectangle 0 0 1000 1000))
    , (S 1, SD (Rectangle 1000 0 1000 1000))
    ]

-- An ultrawide at the origin and a laptop display along its right edge.
leftFrame, rightFrame :: Rectangle
leftFrame = Rectangle 0 30 3440 1410
rightFrame = Rectangle 3440 147 1728 1085

twoScreenSet :: TestStackSet
twoScreenSet = W.StackSet
    { W.current = W.Screen (wsp "a") (S 0) (SD leftFrame)
    , W.visible = [W.Screen (wsp "b") (S 1) (SD rightFrame)]
    , W.hidden = [wsp "c"]
    , W.floating = Map.empty
    }
  where wsp t = W.Workspace t 0 Nothing

-- Three screens showing 1 2 3; the rest hidden.
threeScreens :: [(ScreenId, ScreenDetail)]
threeScreens = [ (S i, SD (Rectangle (fromIntegral i * 1000) 0 1000 800)) | i <- [0 .. 2] ]

tags9 :: [String]
tags9 = ["1", "2", "3", "7", "8", "9", "0", "a", "o"]

fixture3 :: TestStackSet
fixture3 = W.new 0 tags9 (map snd threeScreens)
