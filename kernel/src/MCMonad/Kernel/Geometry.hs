-- | Display coordinates, frame repair and parking. A hidden window must
-- meet the same two-point sliver rule as the daemon's isAlreadyParked.
module MCMonad.Kernel.Geometry
    ( FrameRepair(..), RepairStep(..), repairStep, maxRepairAttempts, retainRepairs, exhaustRepair
    , ParkRetries(..), parkRetry, maxParkRetries, frameIsParked
    , rectOverlapArea, findScreenForWindow, screenAt, crossedScreenTag
    , absoluteFrame, relativeFrame, validFrame, validScreen, nativeFrameOn
    ) where

import Control.Monad (guard)
import Data.Int (Int32)
import Data.List (find)
import qualified Data.List as List
import qualified Data.Map.Strict as M
import Data.Word (Word32)
import Data.Time.Clock (UTCTime, diffUTCTime)
import qualified XMonad.StackSet as W

import MCMonad.Kernel.Types

-- | A user layout can legitimately request a zero-width master or stack.
-- Negative origins occur on displays above or to the left of the primary.
-- JSON cannot represent non-finite coordinates. Check the far edges
-- too so even a finite origin and size cannot overflow the pointer target.
validFrame :: Rectangle -> Bool
validFrame (Rectangle x y w h) =
    w >= 0 && h >= 0 && all finite [x, y, w, h, x + w, y + h]
  where
    finite v = not (isNaN v || isInfinite v)

-- | A display supplies the coordinate system for every drag, including
-- drags of collapsed windows. Only a display needs two positive extents.
validScreen :: Rectangle -> Bool
validScreen r = validFrame r && rect_w r > 0 && rect_h r > 0

-- | Convert an observed drop only if its fractions and their projection
-- fit the coordinate system. Even finite input edges can overflow here.
relativeFrame :: ScreenDetail -> Rectangle -> Maybe W.RationalRect
relativeFrame home@(SD screen@(Rectangle x y w h)) r@(Rectangle u v a b) = do
    guard (validScreen screen && validFrame r)
    let rx = (u - x) / w
        ry = (v - y) / h
        rw = a / w
        rh = b / h
    guard (validFrame (Rectangle rx ry rw rh))
    let result = W.RationalRect (toRational rx) (toRational ry) (toRational rw) (toRational rh)
    guard (validFrame (absoluteFrame home result))
    pure result

-- | Floating geometry is relative to the screen displaying the workspace.
absoluteFrame :: ScreenDetail -> W.RationalRect -> Rectangle
absoluteFrame (SD (Rectangle x y w h)) (W.RationalRect rx ry rw rh) =
    Rectangle (x + fromRational rx * w) (y + fromRational ry * h)
              (fromRational rw * w) (fromRational rh * h)

-- | Per-axis extent of the overlap of two rects (0 where they don't meet).
overlapSides :: Rectangle -> Rectangle -> (Double, Double)
overlapSides a b = (axis rect_x rect_w, axis rect_y rect_h)
  where
    axis pos len = max 0 (min (pos a + len a) (pos b + len b) - max (pos a) (pos b))

-- | Area of the intersection of two rects (0 if they don't overlap).
rectOverlapArea :: Rectangle -> Rectangle -> Double
rectOverlapArea a b = uncurry (*) (overlapSides a b)

-- | Find the screen rectangle for a given window. Falls back to the current
-- screen if the window is not found on any screen.
findScreenForWindow :: WindowRef -> Desktop l -> Rectangle
findScreenForWindow w ws =
    case find (windowOnScreen w) (W.screens ws) of
        Just scr -> screenRect (W.screenDetail scr)
        Nothing  -> screenRect (W.screenDetail (W.current ws))
  where
    windowOnScreen win scr =
        win `elem` W.integrate' (W.stack (W.workspace scr))

-- | Prefer the current screen on ties, including a frame outside every display.
screenAt :: Rectangle -> W.StackSet String l a ScreenId ScreenDetail
         -> W.Screen String l a ScreenId ScreenDetail
screenAt r ws = List.foldl' nearer (W.current ws) (W.visible ws)
  where
    nearer best candidate
        | area candidate > area best = candidate
        | otherwise = best
    area = rectOverlapArea r . screenRect . W.screenDetail

-- | Keep the application's size and the offset from its old display's
-- origin, clamping the offset if the destination is smaller. On the same
-- display, keep even a partly off-screen position the user chose. A saved
-- frame stranded off the display union after unplugging is brought back.
nativeFrameOn :: W.StackSet String l a ScreenId ScreenDetail -> Rectangle -> Rectangle -> Rectangle
nativeFrameOn ws dest r
    | source == dest && not (frameIsParked [source] r) = r
    | otherwise = r { rect_x = translate rect_x rect_w, rect_y = translate rect_y rect_h }
  where
    source = screenRect (W.screenDetail (screenAt r ws))
    translate pos size = pos dest + max 0 (min (size dest - size r) (pos r - pos source))

-- | A drag or a title-bar move can put a native float on another display.
crossedScreenTag :: Eq a => a -> Rectangle -> W.StackSet String l a ScreenId ScreenDetail
                 -> Maybe String
crossedScreenTag wr rect ws = do
    cur <- W.findTag wr ws
    let dropTag = W.tag (W.workspace (screenAt rect ws))
    guard (cur /= dropTag)
    pure dropTag

-- | A hidden window is parked if every display sees at most a sliver.
frameIsParked :: [Rectangle] -> Rectangle -> Bool
frameIsParked screenRects r = all sliver screenRects
  where
    sliver sr = let (w, h) = overlapSides r sr in w <= 2 || h <= 2

-- | Re-park attempts in the one second since the first drift report.
data ParkRetries = ParkRetries
    { prSince :: !UTCTime
    , prAsked :: !Int
    } deriving (Eq, Show)

-- | How many times in one second a hidden window is parked again for
-- reporting itself on screen.
maxParkRetries :: Int
maxParkRetries = 5

-- | Whether to park the hidden windows again for one that has just reported
-- itself on screen, given how often that was done for it already: the new
-- count, or 'Nothing' to leave it.
--
-- Parking a window that cannot be moved makes it report its frame, and a
-- report is what a window is parked for. With a window in native
-- fullscreen that went round a hundred times a second for as long as the
-- fullscreen Space was showing. A window left alone here is parked again
-- by the next front-app change, screen change or workspace switch.
parkRetry :: UTCTime -> Maybe ParkRetries -> Maybe ParkRetries
parkRetry now asked = case asked of
    Just r | diffUTCTime now (prSince r) < 1 ->
        if prAsked r < maxParkRetries then Just r { prAsked = prAsked r + 1 } else Nothing
    _ -> Just (ParkRetries now 1)

-- | The attempt count belongs to one frame decision for one live window.
data FrameRepair
    = FrameRepair { frPid :: !Int32, frWant :: !Rectangle, frAttempts :: !Int }
    | FrameRefused { frPid :: !Int32, frWant :: !Rectangle, frAttempts :: !Int }
    deriving (Show)

-- The final resend may still succeed. Only a later failed readback
-- exhausts the budget. Keep the entry until settlement or a new plan.
exhaustRepair :: FrameRepair -> Maybe FrameRepair
exhaustRepair (FrameRepair pid target attempts)
    | attempts >= maxRepairAttempts = Just (FrameRefused pid target attempts)
exhaustRepair _ = Nothing

-- | A retry belongs to one visible window and one target. Sending another
-- window's frames leaves its budget alone. Parking, changing the target
-- or reusing a window number under a different PID ends that budget.
retainRepairs :: M.Map WindowRef Rectangle -> M.Map Word32 FrameRepair -> M.Map Word32 FrameRepair
retainRepairs positions = M.filterWithKey $ \wid r ->
    M.lookup (WindowRef wid (frPid r)) positions == Just (frWant r)

-- | What to do with a window whose readback found it off its wanted frame.
data RepairStep
    = RepairForget   -- ^ position and size both match: the layout landed, drop the entry
    | RepairDone     -- ^ already re-sent the maximum number of times: leave it
    | RepairResend   -- ^ position and/or size are off: re-send the frame
    deriving (Eq, Show)

-- | How many times a frame is re-sent for a single layout decision before
-- a window that keeps refusing it is left alone.
maxRepairAttempts :: Int
maxRepairAttempts = 3

-- | The repair step for a wanted frame, the observed frame, and how many
-- times the frame has already been re-sent for this layout decision.
--
-- Position and size are treated symmetrically: a window can refuse a
-- cross-display position write outright, with no later event ever
-- correcting it, so a defiance of position alone has to be actively
-- re-sent the same as a defiance of size.
repairStep :: Rectangle -> Rectangle -> Int -> RepairStep
repairStep want actual attempts
    | sameSize && samePosition = RepairForget
    | attempts >= maxRepairAttempts = RepairDone
    | otherwise = RepairResend
  where
    samePosition = abs (rect_x want - rect_x actual) < 1.5
                && abs (rect_y want - rect_y actual) < 1.5
    sameSize = abs (rect_w want - rect_w actual) < 1.5
            && abs (rect_h want - rect_h actual) < 1.5
