import MCMonad
import MCMonad.Compat.XMonadContrib (XMonadWrapper(..))
import qualified XMonad.Layout.ThreeColumns as XMonad
import XMonad.Layout (ChangeLayout(..))
import qualified Data.Map.Strict as Map
import Data.Bits ((.|.))

main :: IO ()
main = mcmonad defaultConfig
    { layoutHook = Layout (XW (XMonad.ThreeColMid 1 0.03 (1/3))
                       ||| Tall 1 0.03 0.5
                       ||| Full)
    , mcWorkspaces = map show [1 :: Int .. 9] ++ map fst extraWsKeys
    , mcKeys = myKeys
    , mouseWarping = False
    }

extraWsKeys :: [(String, KeyCode)]
extraWsKeys =
    [ ("0", k0), ("a", kA), ("z", kZ), ("x", kX), ("c", kC)
    , ("v", kV), ("b", kB)
    , ("y", kY), ("u", kU), ("i", kI), ("o", kO)
    , ("n", kN), ("m", kM)
    ]

myKeys :: MConfig Layout -> Map.Map (Modifiers, KeyCode) (M ())
myKeys conf =
    Map.fromList extras `Map.union` Map.delete (m, kSpace) (defaultKeys conf)
  where
    m = modMask conf
    extras =
        [ ((m, key),                   windows (greedyView ws))
        | (ws, key) <- extraWsKeys
        ]
        ++
        [ ((m .|. shiftMask, key),     windows (shift ws))
        | (ws, key) <- extraWsKeys
        , ws /= "c"
        ]
        ++
        [ ((m, kS),                    toggleSticky)

        , ((m, kF),                    withFocused $ \w -> do
                ws <- gets windowset
                if Map.member w (floating ws)
                    then windows (sink w)
                    else windows (float w (RationalRect 0 0 1 1)))

        , ((m, kD),                    toggleScratchpad "dropdown"
                                           (terminal conf))

        , ((m, kP),                    sendMessage NextLayout)
        ]
