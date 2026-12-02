{-# LANGUAGE OverloadedStrings #-}

module Main (
  main
  ) where

import System.Process
import System.IO
import System.Exit
import System.Directory
import System.Environment (getArgs, setEnv)
import System.Posix.Types (ProcessID)
import System.Posix.User (getEffectiveUserID, getEffectiveGroupID)
import System.Posix.Signals (signalProcess, sigTERM, sigINT, sigKILL, Signal, installHandler, Handler(Ignore))
import System.Posix.Process (getProcessStatus, ProcessStatus)
import System.Posix.Resource (Resource(ResourceOpenFiles), ResourceLimit(..), ResourceLimits(..), getResourceLimit, setResourceLimit)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async
import Control.Exception
import Control.Monad
import Text.Read (readMaybe)
import Data.List (partition, sortOn)
import Data.Maybe (catMaybes)
import Data.Time.Clock (NominalDiffTime, UTCTime, addUTCTime, diffUTCTime, getCurrentTime)
import qualified ShellWords as Sh
import System.FilePath ((</>), takeFileName)
import Log
import WaitAnyOrInterrupt

-- File locations
commandsFile :: FilePath
commandsFile = "commands.txt"

pidFile :: FilePath
pidFile = "pids.txt"

logsDir :: FilePath
logsDir = "logs"

-- | A line of commands.txt. A leading @restart marks a process convoke
-- restarts when it exits (see 'supervise'); any other process that exits stops
-- the whole node.
data Command = Command
  { cmdRestart :: Bool
  , cmdName :: FilePath
  , cmdArgs :: [String]
  }

-- Parse a shell-style command line
parseLine :: String -> Maybe Command
parseLine line =
  case Sh.parse line of
    Left _ -> Nothing
    Right [] -> Nothing
    Right ["@restart"] -> Nothing
    Right ("@restart":cmd:args) -> Just (Command True cmd args)
    Right (cmd:args) -> Just (Command False cmd args)

-- | Processes holding chain or index state that a restart can lose. They stop
-- the node when they exit even if commands.txt marks them @restart, as older
-- files do for strato-indexer and slipstream.
stateful :: [FilePath]
stateful = ["strato-sequencer", "vm-runner", "strato-indexer", "slipstream"]

-- | A running child process, with what it takes to relaunch it.
data Child = Child
  { childCommand :: Command
  , childPid :: ProcessID
  , childStarted :: UTCTime
  , childRestarts :: Int  -- ^ restarts in a row that led to this run; 0 at the first launch
  , childAsync :: Async (ExitCode, ProcessID, FilePath)
  }

-- Launch a command and track its PID
launchCommand :: Command -> IO Child
launchCommand c = do
  let cmd = cmdName c
      args = cmdArgs c
      logFile = logsDir </> cmd
  createDirectoryIfMissing True logsDir
  -- Append so logs survive restarts (like the docker service logs, which use
  -- ">>"); strato-logrotate bounds their growth. Append mode is also required
  -- for rotation via copytruncate: only O_APPEND writers continue at the new
  -- end of file after truncation (a WriteMode handle would keep its old
  -- offset and turn the log into a sparse file).
  h <- openFile logFile AppendMode

  let cp = (proc cmd args)
        { std_out = UseHandle h
        , std_err = UseHandle h
        , create_group = True
        }

  (_, _, _, ph) <- createProcess cp
  mpid <- getPid ph
  case mpid of
    Nothing -> do
      hClose h
      error $ "Could not get PID for: " ++ cmd
    Just pid -> do
      appendFile pidFile (show pid ++ "\n")
      -- Log the full command line: the RTS flags in it are sized per machine
      -- at setup time (see Blockchain.Init.RtsFlags), and support needs to see
      -- what a node is actually running with from convoke.log alone.
      say $ "Started: " ++ unwords (cmd : args) ++ " (PID " ++ show pid ++ ")"
      started <- getCurrentTime
      a <- async $ do
        ec <- waitForProcess ph
        hClose h
        return (ec, pid, cmd)
      return $ Child c pid started 0 a

-- | Rewrite pids.txt from the children that are actually running. A restarted
-- command would otherwise leave its dead PID behind, and 'killAllProcesses'
-- signals every PID it reads: once the kernel recycles that number, shutdown
-- would signal an unrelated process group.
--
-- Written beside it and renamed into place, so an interrupt mid-write leaves
-- the previous list whole for shutdown.
writePidFile :: [Child] -> IO ()
writePidFile children = do
  writeFile tmp $ unlines (map (show . childPid) children)
  renameFile tmp pidFile
  where
    tmp = pidFile ++ ".tmp"




-- Send a signal to the process group led by the given PID.
-- Children are launched with create_group=True, so each recorded PID is a
-- process group leader and negating it targets the whole group. This reaches
-- worker threads/children (e.g. strato-api running with -N4) that would
-- otherwise be orphaned and keep holding resources like listening sockets.
signalGroup :: Signal -> ProcessID -> IO ()
signalGroup sig pid = do
  result <- try $ signalProcess sig (negate pid) :: IO (Either SomeException ())
  case result of
    Left e  -> say $ "Failed to signal group " ++ show pid ++ ": " ++ displayException e
    Right _ -> return ()

-- True if the process has been reaped (no longer exists).
processGone :: ProcessID -> IO Bool
processGone pid = do
  result <- try (getProcessStatus False False pid)
             :: IO (Either SomeException (Maybe ProcessStatus))
  case result of
    Left _        -> return True   -- ESRCH/ECHILD: nothing left to reap
    Right Nothing -> return False  -- still alive
    Right (Just _) -> return True  -- reaped

-- Kill all recorded process groups: SIGTERM, wait, then SIGKILL stragglers.
-- The crashed process is included here on purpose. Its leader PID may already
-- be dead, but children/workers in its group (the orphaned listener) are not,
-- so we must still terminate the whole group.
killAllProcesses :: IO ()
killAllProcesses = do
  exists <- doesFileExist pidFile
  if not exists
    then return ()
    else do
      contents <- readFile pidFile
      let maybePids = mapM readMaybe (lines contents) :: Maybe [ProcessID]
      case maybePids of
        Nothing -> say "Warning: invalid PIDs in pid file"
        Just pids -> do
          forM_ pids $ \pid -> do
            signalGroup sigTERM pid
            say $ "Sent SIGTERM to group " ++ show pid
          -- Give processes a chance to exit cleanly before escalating.
          threadDelay (5 * 1000 * 1000)  -- 5 seconds
          forM_ pids $ \pid -> do
            gone <- processGone pid
            unless gone $ do
              signalGroup sigKILL pid
              say $ "Sent SIGKILL to group " ++ show pid

-- Get the last n elements from a list
tailN :: Int -> [a] -> [a]
tailN n xs = drop (length xs - n) xs

-- Log the last n lines of a file without reading it all into memory.
-- Process logs can grow to many GB; the previous implementation read the
-- entire file as a String (~16 bytes/char), which could OOM the host when a
-- child exited. We seek near the end and only examine the trailing bytes.
tailFile :: Int -> FilePath -> IO ()
tailFile n path = handle onErr $
  withFile path ReadMode $ \h -> do
    size <- hFileSize h
    let maxBytes = 65536 :: Integer  -- enough to hold the last n log lines
        start = max 0 (size - maxBytes)
    when (start > 0) $ hSeek h AbsoluteSeek start
    contents <- hGetContents h
    -- If we started mid-file the first line is likely partial; drop it.
    let ls = lines contents
        ls' = if start > 0 then drop 1 ls else ls
    sayBlock ("Tail of " ++ path ++ ":") (tailN n ls')
  where
    onErr e =
      say $ "Warning: could not tail " ++ path ++ ": " ++ show (e :: SomeException)

-- Start docker compose containers
dockerComposeUp :: IO ()
dockerComposeUp = do
  uid <- show <$> getEffectiveUserID
  gid <- show <$> getEffectiveGroupID
  setEnv "DOCKER_UID" uid
  setEnv "DOCKER_GID" gid
  say "Starting Docker containers..."
  -- Redirect docker compose stderr to stdout (goes to log, not terminal)
  let cp = (proc "docker" ["compose", "-p", "strato", "up", "-d", "--wait"])
             { std_err = UseHandle stdout }
  (_, _, _, ph) <- createProcess cp
  ec <- waitForProcess ph
  case ec of
    ExitSuccess -> say "Docker containers started."
    ExitFailure code -> do
      say $ "ERROR: docker compose up failed with exit code " ++ show code
      -- Compose can leave running containers behind when startup fails.
      dockerComposeDown `catch` \e ->
        say $ "ERROR: Docker cleanup failed: " ++ show (e :: IOException)
      exitWith ec

-- Stop docker compose containers
dockerComposeDown :: IO ()
dockerComposeDown = do
  say "Stopping Docker containers..."
  -- Redirect docker compose stderr to stdout (goes to log, not terminal)
  let cp = (proc "docker" ["compose", "-p", "strato", "down"])
             { std_err = UseHandle stdout }
  (_, _, _, ph) <- createProcess cp
  ec <- waitForProcess ph
  case ec of
    ExitSuccess -> say "Docker containers stopped."
    ExitFailure code ->
      say $ "ERROR: docker compose down failed with exit code " ++ show code

-- | Children inherit convoke's open-file limit, and the usual soft default of
-- 1024 is too low: ethereum-jsonrpc opens a fresh Kafka connection per callVM
-- request and only closes it ~10s after use, so a load test exhausts
-- descriptors ("Too many open files"). Raise the soft limit to 8192, or to the
-- hard limit if that is lower; no privilege is needed for that. Never lower it.
raiseOpenFileLimit :: IO ()
raiseOpenFileLimit = do
  limits <- getResourceLimit ResourceOpenFiles
  let wanted = case hardLimit limits of
        ResourceLimit h -> min 8192 h
        _ -> 8192
  case softLimit limits of
    ResourceLimit s | s < wanted -> do
      setResourceLimit ResourceOpenFiles limits { softLimit = ResourceLimit wanted }
      say $ "Raised open-file soft limit from " ++ show s ++ " to " ++ show wanted
    _ -> return ()

-- | How many times in a row a single command may be restarted before convoke
-- treats its failure as permanent and stops the node.
maxRestarts :: Int
maxRestarts = 8

-- | A child that stays up this long has recovered, so its restart budget is
-- returned. Anything shorter is a crash loop and keeps spending it.
restartBudgetReset :: NominalDiffTime
restartBudgetReset = 300

-- | Pause before the Nth restart, doubling each time up to a cap:
-- 2+4+8+16+30+30+30+30 seconds over the 8 restarts.
restartDelay :: Int -> NominalDiffTime
restartDelay attempt = min 30 (2 * 2 ^ max 0 (attempt - 1))

-- | A restart waiting out its delay.
data Pending = Pending
  { pendingCommand :: Command
  , pendingAttempt :: Int
  , pendingDue :: UTCTime
  }

-- | Wait on the children, restarting those marked @restart when they exit.
--
-- Returns when the node must stop: a process without the mark exited, a marked
-- one used up its restart budget, or one could not be started again. An
-- interrupt arrives as 'UserInterrupt' instead.
--
-- Only processes without state a restart can lose carry the mark (strato-p2p,
-- the API servers, ethereum-discover, ...; see Generator.hs in strato-init).
-- The sequencer, vm-runner and the indexers stop the node when they exit, so a
-- failure there surfaces instead of being replayed; see 'stateful'. A restart waits out its
-- delay as a timer, so convoke goes on watching the other processes meanwhile
-- and stops the node as soon as one of them exits.
supervise :: [Child] -> IO ()
supervise = go []
  where
    go pending children = do
      now <- getCurrentTime
      case sortOn pendingDue pending of
        p : later | pendingDue p <= now -> do
          let cmd = cmdName (pendingCommand p)
          -- Uninterruptible, so an interrupt cannot land between the launch and
          -- the pid file that lets shutdown find the new process.
          attempted <- uninterruptibleMask_ $ do
            r <- try (launchCommand (pendingCommand p))
            either (const $ pure ()) (writePidFile . (: children)) r
            pure r
          case attempted of
            Left e ->
              say $ "Could not restart " ++ cmd ++ ": "
                      ++ displayException (e :: SomeException) ++ ". Stopping the node."
            Right restarted -> go later (restarted { childRestarts = pendingAttempt p } : children)
        queued -> do
          let asyncs = map childAsync children
          event <- case queued of
            [] -> Right <$> waitAny asyncs
            p : _ -> do
              let pause = threadDelay (ceiling (1e6 * realToFrac (diffUTCTime (pendingDue p) now) :: Double))
              if null asyncs then Left <$> pause else race pause (waitAny asyncs)
          case event of
            Left () -> go pending children
            Right (finished, (exitCode, pid, cmd)) -> do
              say $ "ERROR: Process " ++ cmd ++ " (PID " ++ show pid ++ ") exited with: " ++ show exitCode
              tailFile 20 (logsDir </> cmd)
              case partition ((== finished) . childAsync) children of
                (c : _, survivors) | cmdRestart (childCommand c) -> do
                  exitedAt <- getCurrentTime
                  let ranFor = diffUTCTime exitedAt (childStarted c)
                      attempt
                        | ranFor >= restartBudgetReset = 1
                        | otherwise = childRestarts c + 1
                  if attempt > maxRestarts
                    then
                      say $ "Giving up on " ++ cmd ++ ": " ++ show maxRestarts
                              ++ " restarts without staying up for " ++ show restartBudgetReset
                              ++ ". Stopping the node."
                    else do
                      say $ "Restarting " ++ cmd ++ " in " ++ show (restartDelay attempt) ++ " (attempt "
                              ++ show attempt ++ " of " ++ show maxRestarts ++ "; it ran for " ++ show ranFor ++ ")"
                      -- What its group left behind (workers holding its ports)
                      -- goes now. The leader is gone, so usually nothing is left.
                      _ <- try (signalProcess sigKILL (negate pid)) :: IO (Either SomeException ())
                      writePidFile survivors
                      go (Pending (childCommand c) attempt (addUTCTime (restartDelay attempt) exitedAt) : pending)
                         survivors
                _ -> pure ()

main :: IO ()
main = do
  setupLogging
  args <- getArgs
  let noDocker = "--no-docker" `elem` args

  -- Clear previous PID file
  writeFile pidFile ""

  exists <- doesFileExist commandsFile
  unless exists $ error "commands.txt not found"

  rawLines <- lines <$> readFile commandsFile
  commandList <- forM (catMaybes $ map parseLine rawLines) $ \c ->
    if cmdRestart c && takeFileName (cmdName c) `elem` stateful
      then c { cmdRestart = False } <$ say ("Ignoring @restart on " ++ cmdName c ++ ": it stops the node when it exits.")
      else pure c

  unless (not (null commandList)) $
    error "No valid commands found in commands.txt"

  -- Start docker compose first (unless --no-docker)
  unless noDocker dockerComposeUp

  raiseOpenFileLimit
  say $ "Launching " ++ show (length commandList) ++ " processes..."
  -- Before the first wait, so no signal arrives while the handler is unset.
  installInterruptHandler
  children <- mapM launchCommand commandList

  -- SIGTERM and SIGINT arrive as UserInterrupt, wherever supervise is waiting.
  interrupted <- (False <$ supervise children) `catch` \e -> case e of
    UserInterrupt -> True <$ say "Interrupted by Ctrl-C"
    _ -> throwIO e
  -- Finish cleanup even if strato-down signals after a child has failed.
  _ <- installHandler sigTERM Ignore Nothing
  _ <- installHandler sigINT Ignore Nothing
  killAllProcesses

  -- Stop docker compose on shutdown (unless --no-docker)
  unless noDocker dockerComposeDown

  removeFile pidFile `catch` \e ->
    say $ "Warning: could not delete pid file: " ++ show (e :: IOError)
  say "Shutdown complete."
  -- A failure stops the node; say so to whatever started convoke.
  unless interrupted $ exitWith (ExitFailure 1)
