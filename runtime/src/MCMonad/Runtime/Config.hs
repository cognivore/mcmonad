module MCMonad.Runtime.Config
    ( MConfig(..)
    , KeyCode, Modifiers
    , optionMask, commandMask, shiftMask, controlMask
    , minimalConfig, tilingKeys, xmonadClassic
    ) where

import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Bits ((.|.))
import Data.Word (Word32)

import qualified XMonad.StackSet as W

import qualified XMonad.Layout as XMonad (Resize(..), IncMasterN(..), ChangeLayout(..))

import MCMonad.Core
import MCMonad.Config.Keys
import MCMonad.Layout (Tall(..), Full(..), (|||))
import MCMonad.ManageHook (ManageHook, defaultManageHook)
import MCMonad.Runtime.Operations
    ( windows, sendMessage, kill, withFocused, screenWorkspace, viewWorkspace )

-- ---------------------------------------------------------------------------
-- Modifier types

-- | Modifier key bitmask (Carbon RegisterEventHotKey modifier values).
type Modifiers = Word32

-- Carbon modifier masks for RegisterEventHotKey:
-- cmdKey     = 0x0100 = 256
-- shiftKey   = 0x0200 = 512
-- optionKey  = 0x0800 = 2048
-- controlKey = 0x1000 = 4096

-- | Option/Alt key modifier.
optionMask :: Modifiers
optionMask = 0x0800

-- | Command key modifier.
commandMask :: Modifiers
commandMask = 0x0100

-- | Shift key modifier.
shiftMask :: Modifiers
shiftMask = 0x0200

-- | Control key modifier.
controlMask :: Modifiers
controlMask = 0x1000

-- ---------------------------------------------------------------------------
-- Configuration

-- | The user-facing configuration record. Parameterised over the layout type
-- so users can use concrete layouts before they get wrapped in the existential.
data MConfig l = MConfig
    { terminal           :: !String
      -- ^ Default terminal emulator command.
    , layoutHook         :: !(l WindowRef)
      -- ^ The layout algorithm applied to new workspaces.
    , manageHook         :: !ManageHook
      -- ^ Hook to classify new windows (float, shift to workspace, etc.).
    , mcWorkspaces       :: ![String]
      -- ^ Workspace names/tags.
    , modMask            :: !Modifiers
      -- ^ The modifier key used as the "mod" key in keybindings.
    , mcKeys             :: !(MConfig Layout -> Map (Modifiers, KeyCode) (M ()))
      -- ^ Keybinding generator. Given the resolved config, produce a map from
      -- (modifiers, keycode) to actions.
    , borderWidth        :: !Int
      -- ^ Width of window borders in pixels.
    , normalBorderColor  :: !String
      -- ^ Border color for unfocused windows (hex, e.g. "#444444").
    , focusedBorderColor :: !String
      -- ^ Border color for the focused window (hex, e.g. "#ffffff").
    , focusFollowsMouse  :: !Bool
      -- ^ Whether focus follows the mouse pointer.
    , mouseWarping       :: !Bool
      -- ^ Whether to warp the mouse cursor to the focused window on
      -- workspace\/screen changes. Sway disables this.
    , affinity           :: ![AffinityRule]
      -- ^ Which screen role each workspace belongs to; see
      -- "MCMonad.Affinity". Workspaces no rule names belong to 'Primary'.
      -- The minimal configuration does not pin any workspace.
    , viewMode           :: !ViewMode
      -- ^ 'Affine' (a workspace appears on its role's screen and focus
      -- follows it) or 'Classic' (xmonad's greedy view onto the screen
      -- you are on). Default 'Affine'; 'xmonadClassic' flips it.
    , ocrIndex           :: !Bool
      -- ^ Keep an in-memory OCR index of the windows on the displayed
      -- workspaces, so the launcher's window search and its \"where is\"
      -- question can also search window content. The full desktop enables
      -- this unless set to 'False'. It needs the Screen Recording
      -- permission for MCMonadCore.app, and what it reads off the
      -- framebuffer is indexed in memory, never in a log or on the IPC
      -- socket. Confirmed Claude searches and separately opted-in What's up
      -- monitoring can send excerpts to the provider. This flag does not
      -- enable cloud monitoring.
    , linkBrowsers       :: ![String]
      -- ^ Bundle identifiers of the browsers links may open in, e.g.
      -- @["net.librewolf.librewolf", "com.google.Chrome"]@. mcmonad then
      -- becomes the default browser (macOS asks once) and passes every link
      -- on to the nearest window of any of them; the order decides between
      -- browsers on the same workspace. See "MCMonad.Links". A link opened on
      -- a hidden workspace opens without changing the view, with a
      -- notification. Default @[]@: links are none of mcmonad's business.
    , logHook            :: !(M ())
      -- ^ Action run after every state change (e.g. update a status bar).
    , startupHook        :: !(M ())
      -- ^ Action run once at startup.
    }

-- | A tiler without terminal, launcher or desktop shortcuts.
minimalConfig :: MConfig Layout
minimalConfig = MConfig
    { terminal           = ""
    , layoutHook         = Layout (Tall 1 0.03 0.5 ||| Full)
    , manageHook         = defaultManageHook
    , mcWorkspaces       = map show [1 :: Int .. 9]
    , modMask            = optionMask
    , mcKeys             = tilingKeys
    , borderWidth        = 2
    , normalBorderColor  = "#444444"
    , focusedBorderColor = "#ffffff"
    , focusFollowsMouse  = True
    , mouseWarping       = True
    , affinity           = []
    , viewMode           = Affine
    , ocrIndex           = False
    , linkBrowsers       = []
    , logHook            = return ()
    , startupHook        = return ()
    }

-- | xmonad's classic behaviour: viewing a workspace pulls it onto the
-- screen you are on and focus stays put. Affinity rules are ignored.
--
-- @
-- main = mcmonad (xmonadClassic defaultConfig)
-- @
xmonadClassic :: MConfig l -> MConfig l
xmonadClassic cfg = cfg { viewMode = Classic }

-- | Window management keys shared by both executable profiles.
tilingKeys :: MConfig Layout -> Map (Modifiers, KeyCode) (M ())
tilingKeys conf = Map.fromList $
    -- Focus
    [ ((m, kJ),      windows W.focusDown)
    , ((m, kK),      windows W.focusUp)
    , ((m, kReturn), windows W.swapMaster)

    -- Swap
    , ((m .|. shiftMask, kJ), windows W.swapDown)
    , ((m .|. shiftMask, kK), windows W.swapUp)

    -- Layout
    , ((m, kH),      sendMessage XMonad.Shrink)
    , ((m, kL),      sendMessage XMonad.Expand)
    , ((m, kSpace),  sendMessage XMonad.NextLayout)
    , ((m, kComma),  sendMessage (XMonad.IncMasterN 1))
    , ((m, kPeriod), sendMessage (XMonad.IncMasterN (-1)))

    -- Window management
    , ((m .|. shiftMask, kC),      kill)
    , ((m, kT),                    withFocused $ \w -> windows (W.sink w))
    ]
    ++
    -- Workspaces: Mod-1..9 to view (by affinity), Mod-Shift-1..9 to shift
    [ ((mask, key), act)
    | (ws, key) <- zip (mcWorkspaces conf) [k1, k2, k3, k4, k5, k6, k7, k8, k9]
    , (act, mask) <- [(viewWorkspace ws, m), (windows (W.shift ws), m .|. shiftMask)]
    ]
    ++
    -- Screens: Mod-{w,e,r} to focus, Mod-Shift-{w,e,r} to shift
    [ ((mask, key), screenWorkspace sc >>= maybe (return ()) (windows . action))
    | (key, sc) <- zip [kW, kE, kR] [0..]
    , (action, mask) <- [(W.view, m), (W.shift, m .|. shiftMask)]
    ]
  where
    m = modMask conf
