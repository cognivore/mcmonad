module MCMonad.Control.CLI (main) where

import Control.Exception (IOException, bracket, try)
import Control.Monad (unless)
import Data.Aeson (decodeStrict', encode)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy.Char8 as BL
import Network.Socket
import Network.Socket.ByteString (recv, sendAll)
import System.Directory (getHomeDirectory)
import System.Environment (getArgs)
import System.Exit (die, exitFailure)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorType)
import System.Posix.User (getEffectiveUserID)
import System.Timeout (timeout)

import MCMonad.Control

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
            home <- getHomeDirectory
            let path = home </> ".config" </> "mcmonad" </> "query.sock"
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
                    readReply sock
                case result of
                    Just (Right (Just reply)) | confirmsReply request reply ->
                        BL.putStrLn (encode reply)
                    Just (Right (Just reply@(Failed _))) ->
                        BL.putStrLn (encode reply) >> exitFailure
                    Just (Left e) -> die (explain Unconfirmed ++ " Socket failure (" ++ show (ioeGetErrorType e) ++ ").")
                    Nothing -> die (explain Unconfirmed ++ " The response timed out.")
                    _ -> die (explain Unconfirmed ++ " Missing or invalid reply. Check both McMonad versions.")

readReply :: Socket -> IO (Maybe Reply)
readReply sock = go (1024 * 1024) []
  where
    go 0 _ = pure Nothing
    go remaining parts = do
        part <- recv sock (min remaining 8192)
        if BS.null part then pure Nothing else
            case BS.elemIndex 10 part of
                Nothing -> go (remaining - BS.length part) (part : parts)
                Just n -> pure (decodeStrict' (BS.concat (reverse (BS.take n part : parts))))
