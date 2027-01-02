{-# LANGUAGE OverloadedStrings #-}
-- | Which browser window a link opens in: the rules themselves, then the
-- same over the wire against the real event loop.
module Main where

import Control.Monad (unless, void)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import qualified Data.Map.Strict as Map
import Data.List (elemIndex)
import Data.Text (Text)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.Links
import Replay

main :: IO ()
main = rules >> replayMain "links" replay

-- Processes 1.. are terminals, 90 is the browser.
-- 91 is a second browser, listed after it.
rank :: WindowRef -> Maybe Int
rank w = elemIndex (wrPid w) [90, 91]

term, web, other :: Int -> WindowRef
other n = WindowRef (fromIntegral (800 + n)) 91
term n = WindowRef (fromIntegral (100 + n)) (fromIntegral n)
web n = WindowRef (fromIntegral (900 + n)) 90

type Desk = W.StackSet String () WindowRef ScreenId ()

-- | Three screens showing a (current), b and c; everything else is hidden.
-- Screen 1 is the secondary one, screen 2 the tertiary.
desk :: [(String, [WindowRef])] -> Desk
desk contents = W.StackSet (screen "a" 0) [screen "c" 2, screen "b" 1]
                           (map workspace ["h", "i", "j"]) Map.empty
  where
    screen tag sid = W.Screen (workspace tag) (S sid) ()
    workspace tag = W.Workspace tag () (lookup tag contents >>= W.differentiate)

roles :: Map.Map ScreenId ScreenRole
roles = Map.fromList [(S 0, Primary), (S 1, Secondary), (S 2, Tertiary)]

rules :: IO ()
rules = do
    let plan = planLink True rank roles
        said from to = Just (LinkNotice from to)
        check :: (Eq a, Show a) => String -> a -> a -> IO ()
        check what got want = unless (got == want) $
            fail (what ++ ": expected " ++ show want ++ ", got " ++ show got)
        shows' what last' origin d want = check what (plan last' origin (desk d)) (ShowIn want)
        quiet what last' origin d want notice =
            check what (Just (plan last' origin (desk d))) (QuietlyIn want <$> notice)

    -- The focus wins browser ties. If it is not a browser, retain
    -- workspace order on both sides of the focus.
    let atSecond = W.focusDown . desk . pure . (,) "a"
        pick = plan Nothing (Watched "a")
    check "a focused browser wins an equal rank"
        (pick (atSecond [web 2, web 3])) (ShowIn (Just (web 3)))
    check "workspace order survives moving focus below the browsers"
        (pick (W.focusDown (atSecond [web 3, web 1, term 2, web 2])))
        (ShowIn (Just (web 3)))
    check "the current workspace wins even when a sibling has focus"
        (linkOrigin [90] (desk [("c", [web 1]), ("a", [term 2, web 4])]))
        (Watched "a")

    -- From something the user can see.
    shows' "same workspace first" (Just (web 9)) (Watched "b")
        [("a", [web 1]), ("b", [term 1, web 2]), ("h", [web 9])] (Just (web 2))
    shows' "then the current screen" Nothing (Watched "b")
        [("a", [web 1]), ("b", [term 1]), ("c", [web 3])] (Just (web 1))
    shows' "then the other screens by role" Nothing (Watched "a")
        [("a", [term 1]), ("b", [web 2]), ("c", [web 3])] (Just (web 2))
    shows' "any screen beats the last used" (Just (web 9)) (Watched "a")
        [("a", [term 1]), ("c", [web 3]), ("h", [web 9])] (Just (web 3))
    shows' "none on a screen: the last used" (Just (web 8)) (Watched "a")
        [("h", [web 9]), ("i", [web 8])] (Just (web 8))
    shows' "no browser window at all" Nothing (Watched "a") [("a", [term 1])] Nothing
    shows' "a last used window that is gone" (Just (web 7)) (Watched "a")
        [("i", [web 8])] (Just (web 8))

    -- Several browsers: the nearest wins, and the order only breaks ties.
    shows' "a nearer second browser" (Just (web 9)) (Watched "b")
        [("a", [web 1]), ("b", [term 1, other 2])] (Just (other 2))
    shows' "both on one workspace" Nothing (Watched "b")
        [("b", [other 2, web 3])] (Just (web 3))
    shows' "the last used of either" (Just (other 9)) (Watched "a")
        [("h", [web 8]), ("i", [other 9])] (Just (other 9))
    quiet "a worker's own second browser" (Just (web 9)) (Unwatched "h")
        [("b", [web 2]), ("h", [other 5]), ("i", [web 9])] (Just (other 5)) (said (Just "h") (Just "h"))
    quiet "the second browser on the secondary screen" (Just (web 9)) (Unwatched "h")
        [("a", [web 1]), ("b", [other 2]), ("i", [web 9])] (Just (other 2)) (said (Just "h") (Just "b"))

    -- From a hidden workspace.
    quiet "same hidden workspace first" (Just (web 9)) (Unwatched "h")
        [("b", [web 2]), ("h", [term 1, web 5]), ("i", [web 9])] (Just (web 5)) (said (Just "h") (Just "h"))
    quiet "then the secondary screen" (Just (web 9)) (Unwatched "h")
        [("a", [web 1]), ("b", [web 2]), ("i", [web 9])] (Just (web 2)) (said (Just "h") (Just "b"))
    quiet "not some other screen" (Just (web 9)) (Unwatched "h")
        [("a", [web 1]), ("c", [web 3]), ("i", [web 9])] (Just (web 9)) (said (Just "h") (Just "i"))
    quiet "no browser window for a worker" Nothing (Unwatched "h")
        [("h", [term 1])] Nothing (said (Just "h") Nothing)
    quiet "untraced prefers a screen" (Just (web 9)) Untraced
        [("c", [web 3]), ("i", [web 9])] (Just (web 3)) (said Nothing (Just "c"))
    check "no picking: the last used, truthfully named"
        (planLink False rank roles (Just (web 9)) (Unwatched "h")
            (desk [("h", [web 5]), ("i", [web 9])]))
        (QuietlyIn (Just (web 9)) (LinkNotice (Just "h") (Just "i")))

    check "no picking and none known: none named"
        (planLink False rank roles Nothing (Unwatched "h") (desk [("h", [web 5])]))
        (QuietlyIn Nothing (LinkNotice (Just "h") Nothing))

    -- Who sent it.
    let from pids = linkOrigin pids . desk
    check "a shell under a terminal" (from [55, 44, 1, 7] [("h", [term 1])]) (Unwatched "h")
    check "a terminal on a screen" (from [55, 2] [("c", [term 2])]) (Watched "c")
    check "nearest ancestor wins" (from [3, 2] [("c", [term 2]), ("h", [term 3])]) (Unwatched "h")
    check "several windows: one on a screen" (from [90] [("h", [web 1]), ("b", [web 2])]) (Watched "b")
    check "no window at all" (from [55] []) (Watched "a")
    check "already exited" (from [] [("h", [term 1])]) Untraced

-- | One command, as far as this replay looks at it.
data Seen = Seen Text Object

instance FromJSON Seen where
    parseJSON = withObject "command" $ \o -> flip Seen o <$> o .: "cmd"

replay :: Brain -> IO ()
replay brain = do
    let named n (Seen cmd _) = cmd == n
        create w p app = event brain "window-created"
            [ "windowId" .= (w :: Int), "pid" .= (p :: Int), "frame" .= screenFrame
            , "bundleId" .= (app :: Text) ]
        settled = through brain (named "set-overlay-state") :: IO [Seen]
        open n pids = event brain "link-opened"
            [ "id" .= (n :: Int), "senderPids" .= (pids :: [Int]), "retarget" .= True
            , "windowId" .= (12 :: Int), "pid" .= (90 :: Int) ]
        field o k = parseMaybe (.: k) o :: Maybe Value
        answer = do
            seen <- through brain (named "open-link")
            case reverse seen of
                Seen _ o : before -> pure (o, [ c | Seen c _ <- before ])
                []                -> fail "No answer to a link."
    void $ startEmpty brain
    -- A worker on r1; the browser on the workspace in view.
    event brain "menu-view-workspace" ["tag" .= ("r1" :: Text)] >> void settled
    create 11 101 "com.mitchellh.ghostty" >> void settled
    event brain "menu-view-workspace" ["tag" .= ("1" :: Text)] >> void settled
    create 12 90 "org.example.browser" >> void settled

    open 7 [500, 101]
    (o, before) <- answer
    unless (map (field o) ["id", "quiet", "from"] == [Just (Number 7), Just (Bool True), Just (String "r1")]) $
        fail ("A worker's link was answered with " ++ show o)
    -- Nothing on the way to the answer moves the user.
    unless (all (`notElem` ["focus-window", "reveal", "set-frames"]) before) $
        fail ("A worker's link changed the view: " ++ show before)
    putStrLn "Links passed: rules, origins, and a worker's link answered in place."
