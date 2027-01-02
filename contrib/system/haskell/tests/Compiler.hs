-- | Use this executable as the fake compiler and its output. With no
-- arguments test the library. Pass the built full mcmonad to exercise its
-- --recompile entry point in the same isolated homes.
module Main where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket, finally)
import Control.Monad (forM_, unless, when)
import Data.Bits ((.&.))
import Data.List (isInfixOf, isPrefixOf)
import System.Directory
import System.Environment (getArgs, getEnv, getEnvironment, getExecutablePath)
import System.Exit (ExitCode(..), exitFailure, exitWith)
import System.FilePath ((</>), takeDirectory)
import System.Info (arch, os)
import System.IO (hClose, hPutStrLn, readFile', stderr, stdout)
import System.Posix.Files (createLink, createSymbolicLink, fileID, fileMode, getFileStatus, setFileMode)
import System.Posix.Temp (mkdtemp)
import System.Posix.User (getEffectiveUserID)
import System.Process
import System.Timeout (timeout)

import MCMonad.IPC (protocolVersion)
import MCMonad.System (recompile, recompileOrFallback)

main :: IO ()
main = do
    args <- getArgs
    case args of
        ["--check-home"] -> checkHome
        ["--recompile"] -> do
            checkHome
            ok <- recompile
            unless ok exitFailure
        ["--recompile", "--fallback"] -> do
            checkHome
            ok <- recompileOrFallback
            unless ok exitFailure
        "--make" : rest -> fakeCompiler rest
        ["--protocol-version"] -> fakeProbe
        [] -> getExecutablePath >>= tests
        [cli] -> makeAbsolute cli >>= tests
        _ -> fail "Expected an optional mcmonad executable."

require :: Bool -> String -> IO ()
require condition message = unless condition (fail message)

bounded :: String -> IO a -> IO a
bounded label action = timeout 15_000_000 action >>= maybe (fail label) pure

checkHome :: IO ()
checkHome = do
    expected <- getEnv "EXPECTED_HOME"
    actual <- getHomeDirectory
    require (actual == expected) "This platform did not honor the isolated HOME"

version :: String
version = show protocolVersion

fakeCompiler :: [String] -> IO ()
fakeCompiler args = do
    checkHome
    mode <- getEnv "BUILD_CASE"
    home <- getHomeDirectory
    let root = home </> ".config/mcmonad"
        modules = root </> "modules"
        value key = case dropWhile (/= key) args of
            _ : x : _ -> pure x
            _ -> fail ("Missing compiler option " ++ key)
    stage <- value "-outputdir"
    candidate <- value "-o"
    hasModules <- doesDirectoryExist modules
    private stage 0o700
    require (takeDirectory stage == root && takeDirectory candidate == stage)
        "GHC must write beside the configuration in a private staging directory"
    require (all (`elem` args) [root </> "mcmonad.hs", "-i", "-fforce-recomp"])
        "GHC must always clear the implicit search path and rebuild"
    require ((("-i" ++ modules) `elem` args) == hasModules)
        "The search path must include exactly the installed modules directory"
    writeFile (stage </> "Main.o") "new"
    writeFile (stage </> "Main.hi") "new"
    putStrLn "PRIVATE compiler output"
    hPutStrLn stderr "PRIVATE compiler details"
    when ("stuck-scratch" `isPrefixOf` mode) $ do
        let locked = stage </> "temporary"
        createDirectory locked
        writeFile (locked </> "PRIVATE") "scratch"
        setFileMode locked 0o500
    case mode of
        "stuck-scratch-failure" -> exitWith (ExitFailure 42)
        "compiler-error" -> exitWith (ExitFailure 42)
        "missing-output" -> pure ()
        _ -> do
            when (mode == "hold") $ do
                writeFile (root </> "started") ""
                bounded "Compiler did not receive release" $ awaitFile (root </> "release")
            getExecutablePath >>= copyProgram candidate

awaitFile :: FilePath -> IO ()
awaitFile file = do
    present <- doesFileExist file
    unless present (threadDelay 10_000 >> awaitFile file)

copyProgram :: FilePath -> FilePath -> IO ()
copyProgram dest source = do
    copyFile source dest
    setFileMode dest 0o700

fakeProbe :: IO ()
fakeProbe = do
    checkHome
    mode <- getEnv "BUILD_CASE"
    hPutStrLn stderr "PRIVATE probe details"
    case mode of
        "probe-error" -> putStrLn version >> exitWith (ExitFailure 43)
        "wrong" -> print (protocolVersion + 1)
        "junk" -> putStrLn (version ++ "PRIVATE")
        "leading-zero" -> putStrLn ('0' : version)
        "carriage" -> putStr (version ++ "\r\n")
        "space" -> putStr (' ' : version)
        "extra" -> putStrLn (version ++ "\n")
        "empty" -> pure ()
        "large" -> putStr (replicate 1_000_000 '9')
        "timeout" -> threadDelay 20_000_000
        "timeout-after-eof" -> putStrLn version >> hClose stdout >> threadDelay 20_000_000
        "replace" -> do
            program <- getExecutablePath
            copyProgram (program ++ ".other") program
            renameFile (program ++ ".other") program
            putStrLn version
        "bare" -> putStr version
        _ -> putStrLn version

private :: FilePath -> Int -> IO ()
private path mode = do
    actual <- fileMode <$> getFileStatus path
    require (actual .&. 0o777 == fromIntegral mode) "Unexpected permissions on a private file"

tests :: FilePath -> IO ()
tests cli = do
    self <- getExecutablePath
    tmp <- getTemporaryDirectory
    env0 <- getEnvironment
    bracket (mkdtemp (tmp </> "mcmonad PRIVATE ")) removeDirectoryRecursive $ \home -> do
        let root = home </> ".config/mcmonad"
            source = root </> "mcmonad.hs"
            binary = root </> ("mcmonad-" ++ arch ++ "-" ++ os)
            stamp = binary ++ ".proto"
            report = root </> "recompile.log"
            child command compiler mode args = (proc command args)
                { env = Just $ [("HOME",home),("EXPECTED_HOME",home),("BUILD_CASE",mode)]
                    ++ [("MCMONAD_GHC",ghc) | Just ghc <- [compiler]]
                    ++ filter ((`notElem` ["HOME","EXPECTED_HOME","BUILD_CASE","MCMONAD_GHC"]) . fst) env0
                , cwd = Just home }
            run command wantSuccess = do
                let fixture = maybe "" (" for " ++) (env command >>= lookup "BUILD_CASE")
                (exit,out,err) <- bounded ("Recompilation stalled" ++ fixture) $
                    readCreateProcessWithExitCode command ""
                require (not ("PRIVATE" `isInfixOf` (out ++ err))) "Private output leaked to the public log"
                require ((exit == ExitSuccess) == wantSuccess) ("Unexpected recompile result. " ++ err)
                pure err
            invoke mode ok = run (child cli (Just self) mode ["--recompile"]) ok
            fallback mode ok = run (child cli (Just self) mode ["--recompile","--fallback"]) ok
            disabled = do
                old <- readFile' binary
                active <- doesPathExist stamp
                require (old == "known-good" && not active) "Fallback must disable only the stamp"
            retained = do
                old <- readFile' binary
                previous <- readFile' stamp
                require (old == "known-good" && previous == version ++ "\n") "The previous installation changed"
            cleaned = do
                files <- listDirectory root
                require (not (any (isPrefixOf ".mcmonad-build-") files)) "Compiler scratch data survived"
            installed = do
                private binary 0o700
                private stamp 0o600
                actual <- readFile' stamp
                require (actual == version ++ "\n") "The installed stamp is not canonical"
                cleaned
        _ <- run (child self Nothing "" ["--check-home"]) True
        _ <- invoke "compiler-error" True
        exists <- doesPathExist root
        require (not exists) "Recompilation without source created a configuration directory"

        createDirectoryIfMissing True root
        writeFile binary "known-good"
        writeFile stamp (version ++ "\n")
        _ <- fallback "compiler-error" True
        retained
        writeFile source "PRIVATE fixture"
        forM_ ["Main.o","Main.hi"] $ \file -> writeFile (root </> file) "stale"
        forM_ ["compiler-error","missing-output","probe-error","wrong","junk","leading-zero","carriage",
               "space","extra","empty","large","timeout","timeout-after-eof","replace"] $ \mode -> do
            err <- invoke mode False
            require ("recompile.log" `isInfixOf` err) ("No location for the private report after " ++ mode)
            private report 0o600
            detail <- readFile' report
            require ("PRIVATE compiler details" `isInfixOf` detail) "Lost compiler diagnostic"
            when ("timeout" `isPrefixOf` mode) $
                require ("within five seconds" `isInfixOf` detail)
                    ("The protocol check lost the reason for rejecting " ++ mode)
            when (mode == "probe-error") $
                require ("PRIVATE probe details" `isInfixOf` detail && "43" `isInfixOf` detail)
                    "Lost probe cause and exit status"
            retained
            cleaned
        _ <- run (child cli (Just (home </> "PRIVATE missing compiler")) "" ["--recompile"]) False
        retained

        forM_ ["compiler-error","probe-error","wrong"] $ \mode -> do
            warning <- fallback mode True
            require (all (`isInfixOf` warning) ["warning:", "bundled configuration", "recompile.log"])
                "Activation must tell the user that fallback was used and where to find the cause"
            private report 0o600
            detail <- readFile' report
            require ("PRIVATE compiler details" `isInfixOf` detail) "Fallback lost the compiler report"
            disabled
            cleaned
            writeFile stamp (version ++ "\n")

        -- A supervisor may start the compiler without diagnostic streams.
        let silent = child cli (Just self) "compiler-error" ["--recompile","--fallback"]
        withCreateProcess silent { std_out = NoStream, std_err = NoStream } $ \_ _ _ ph -> do
            status <- bounded "Closing diagnostic streams stalled fallback" (waitForProcess ph)
            require (status == ExitSuccess) "An unavailable log reversed the fallback decision"
        disabled
        writeFile stamp (version ++ "\n")

        -- A dangling source is a source failure, unlike an absent source.
        removeFile source
        createSymbolicLink (home </> "missing") source
        _ <- invoke "ok" False
        retained
        _ <- fallback "ok" True
        disabled
        _ <- fallback "ok" True
        disabled
        removeFile source
        writeFile source "PRIVATE fixture"

        createDirectory stamp
        failure <- fallback "compiler-error" False
        require ("Could not disable" `isInfixOf` failure && "42" `isInfixOf` failure)
            "A failed stamp removal must retain its cause and the original compiler error"
        removeDirectory stamp
        writeFile stamp (version ++ "\n")
        retained

        let paused = child cli (Just self) "hold" ["--recompile"]
        withCreateProcess paused { std_out = NoStream, std_err = NoStream } $ \_ _ _ ph -> do
            (do bounded "The first compiler did not start" (awaitFile (root </> "started"))
                _ <- invoke "ok" False
                _ <- fallback "compiler-error" False
                retained) `finally` writeFile (root </> "release") ""
            result <- bounded "The first compiler did not finish" (waitForProcess ph)
            require (result == ExitSuccess) "The winning compiler did not publish"
        installed

        createDirectory (root </> "modules")
        let inode = fileID <$> getFileStatus binary
            replace reason = do
                previous <- inode
                _ <- invoke "ok" True
                installed
                current <- inode
                require (previous /= current) ("Reused " ++ reason)
        original <- inode
        removeFile stamp
        _ <- fallback "bare" True
        installed
        same <- inode
        require (original == same) "An identical rebuild replaced the executable while repairing its stamp"
        -- A compiler can leave read-only intermediate directories behind.
        -- Root can delete their contents regardless of directory permissions.
        owner <- getEffectiveUserID
        let releaseScratch = do
                files <- listDirectory root
                forM_ (filter (isPrefixOf ".mcmonad-build-") files) $ \name ->
                    removePathForcibly (root </> name)
        when (owner == 0) $ putStrLn "Skipping the permission-based cleanup test as root."
        when (owner /= 0) $ forM_ [invoke, fallback] $ \command -> do
            before <- inode
            appendFile binary "old"
            warning <- command "stuck-scratch" True `finally` releaseScratch
            installed
            after <- inode
            require (before /= after && all (`isInfixOf` warning) ["warning:", "temporary"])
                "A cleanup warning must preserve the new executable and its stamp"
            err <- command "stuck-scratch-failure" False `finally` releaseScratch
            installed
            active <- inode
            require (active == after && all (`isInfixOf` err) ["42", "recompile.log", "temporary"])
                "A cleanup error must preserve the failed build's cause and current executable"
        _ <- invoke "wrong" False
        installed
        appendFile binary "different tail"
        replace "an executable with extra data after the last matching block"
        setFileMode binary 0o755
        replace "a non-private executable"
        forM_ [createSymbolicLink, createLink] $ \link -> do
            let alias = root </> "alias"
            renameFile binary alias
            link alias binary
            replace "a linked executable"
            removeFile alias
        removeFile binary
        _ <- invoke "ok" True
        installed
        forM_ ["Main.o","Main.hi"] $ \file -> do
            old <- readFile' (root </> file)
            require (old == "stale") "GHC wrote beside the source"

        let bundled = home </> "mcmonad"
        copyProgram bundled cli
        copyProgram (home </> "mcmonad-ghc") self
        _ <- run (child bundled Nothing "ok" ["--recompile"]) True
        installed

        -- The optional full-executable check also drives a real GHC.
        -- The source is a symlink, as installed by home-manager.
        when (cli /= self) $ do
            _ <- run (child cli Nothing "" ["--recompile","--resume"]) False
            _ <- run (child cli Nothing "" ["--fallback"]) False
            ghc <- findExecutable "ghc" >>= maybe (fail "The CLI integration test needs GHC") pure
            let linked = home </> "configuration.hs"
                helper = root </> "modules/Setting.hs"
                compile = run (child cli (Just ghc) "" ["--recompile"])
                result expected = do
                    (exit,out,_) <- readCreateProcessWithExitCode (child binary Nothing "" []) ""
                    require (exit == ExitSuccess && out == expected ++ "\n")
                        "The installed program did not use the expected module version"
            removeFile source
            createSymbolicLink linked source
            writeFile linked $ unlines
                [ "import System.Environment (getArgs)"
                , "import Setting"
                , "main = do"
                , "  args <- getArgs"
                , "  putStrLn (if args == [\"--protocol-version\"] then " ++ show version ++ " else value)"
                ]
            forM_ ["first","later"] $ \value -> do
                writeFile helper ("module Setting where\nvalue = " ++ show value ++ "\n")
                _ <- compile True
                installed
                result value
            writeFile helper "module Setting where\nvalue = PRIVATE_BROKEN_VALUE\n"
            _ <- compile False
            detail <- readFile' report
            require ("PRIVATE_BROKEN_VALUE" `isInfixOf` detail) "The private GHC report lost the failing expression"
            result "later"
            installed
            removeFile source
            _ <- compile True
            result "later"
            writeFile source "PRIVATE fixture"

        -- The compiler and probe succeeded, but the new program cannot
        -- replace a directory. An old stamp must not authorise the path.
        removeFile binary
        createDirectory binary
        _ <- invoke "ok" False
        writeFile stamp (version ++ "\n")
        _ <- fallback "ok" False
        valid <- doesPathExist stamp
        require (not valid) "Failed publication left an active protocol stamp"
        cleaned
    putStrLn "Isolated compiler, protocol checks, serialization and publication passed."
