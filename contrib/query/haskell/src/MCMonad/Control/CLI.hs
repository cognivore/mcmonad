module MCMonad.Control.CLI (main) where

import Control.Exception (IOException, bracket, try)
import Control.Monad (unless)
import Data.Aeson (decodeStrict', encode)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy.Char8 as BL
import Network.Socket
import Network.Socket.ByteString (sendAll)
import System.Environment (getArgs)
import System.Exit (die, exitFailure)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorType)
import System.Posix.User (getEffectiveUserID)
import System.Timeout (timeout)

import MCMonad.Control
import MCMonad.IPC (readSocketReply)
import MCMonad.Runtime.Operations (getConfigDir)

usage :: String
usage = unlines
    [ "mcmonadctl status [--guarded]"
    , "mcmonadctl view WORKSPACE [--if-current REVISION]"
    , "mcmonadctl shift WINDOW_ID PID FROM_WORKSPACE TO_WORKSPACE [--if-current REVISION]"
    , "Use the revision from guarded status to reject intervening desktop changes."
    ]

main :: IO ()
main = getArgs >>= \args -> case args of
    ["--help"] -> putStr usage
    _ -> case parseRequest ("v1" : args) of
        Left e -> die (explain e ++ "\n" ++ usage)
        Right request -> do
            let line = BL.toStrict (encode (requestArgs request))
            unless (BS.length line <= 4096) $ die "The command exceeds 4096 bytes. Nothing was sent."
            path <- (</> "query.sock") <$> getConfigDir
            bracket (socket AF_UNIX Stream defaultProtocol) close $ \sock -> do
                connected <- timeout 1000000 $ try @IOException $ do
                    connect sock (SockAddrUnix path)
                    (_, peer, _) <- getPeerCredential sock
                    uid <- getEffectiveUserID
                    pure (peer == Just (fromIntegral uid))
                case connected of
                    Just (Right verified) -> unless verified $
                        die "Could not verify the McMonad user. Nothing was sent. Check the socket owner."
                    Just (Left e) -> die ("Could not reach McMonad (" ++ show (ioeGetErrorType e)
                                          ++ "). Nothing was sent. Check that the core is running.")
                    Nothing -> die "McMonad did not accept the connection. Nothing was sent. Check that the core is running."
                result <- timeout 5000000 $ try @IOException $ do
                    sendAll sock (BS.snoc line 10)
                    bytes <- readSocketReply (1024 * 1024) sock
                    pure (bytes >>= decodeStrict')
                case result of
                    Just (Right (Just reply)) | confirmsReply request reply ->
                        BL.putStrLn (encode reply)
                    Just (Right (Just reply@(Failed _))) ->
                        BL.putStrLn (encode reply) >> exitFailure
                    Just (Left e) -> die (explain Unconfirmed ++ " Socket failure (" ++ show (ioeGetErrorType e) ++ ").")
                    Nothing -> die (explain Unconfirmed ++ " The response timed out.")
                    _ -> die (explain Unconfirmed ++ " Missing or invalid reply. Check both McMonad versions.")
