module Octo.Compiler.Host
  ( ExecResult
  , WorkerSpec
  , cliArgs
  , getEnv
  , cwd
  , selfDir
  , realPath
  , removeAll
  , renameFile
  , writeFileUtf8
  , writeFileIfChanged
  , readFileUtf8
  , fileExists
  , lookPath
  , discoverSpagoGlobs
  , scanFfiModuleDeps
  , projectUsesAff
  , hashTargetSlice
  , stageGoMod
  , stageDistDir
  , packageCliBinary
  , maybeRunBundledCliOrDaemon
  , copyDirContents
  , pingEndpoint
  , checkManifestHealth
  , runCommand
  , runCommandsParallel
  , supervise
  , serveBuiltManifest
  , serveCliManifest
  , devWatch
  , exitCode
  ) where

import Prelude

import Effect (Effect)

type ExecResult =
  { code :: Int
  , stdout :: String
  , stderr :: String
  }

type WorkerSpec =
  { target :: String
  , command :: String
  , args :: Array String
  , isOrchestrator :: Boolean
  , listenSock :: String
  , poolSize :: Int
  , maxRequests :: Int
  }

foreign import cliArgs :: Effect (Array String)
foreign import getEnv :: String -> Effect String
foreign import cwd :: Effect String
foreign import selfDir :: Effect String
foreign import realPath :: String -> Effect String
foreign import removeAll :: String -> Effect Unit
foreign import renameFile :: String -> String -> Effect Unit
foreign import writeFileUtf8 :: String -> String -> Effect Unit
foreign import writeFileIfChanged :: String -> String -> Effect Boolean
foreign import readFileUtf8 :: String -> Effect String
foreign import fileExists :: String -> Effect Boolean
foreign import lookPath :: String -> Effect String
foreign import discoverSpagoGlobs :: String -> Effect (Array String)
foreign import scanFfiModuleDeps :: String -> Effect (Array String)
foreign import projectUsesAff :: String -> Effect Boolean
foreign import hashTargetSlice :: String -> String -> Array String -> Effect String
foreign import stageGoMod :: String -> String -> Effect String
foreign import stageDistDir
  :: String
  -> String
  -> String
  -> Boolean
  -> String
  -> String
  -> String
  -> String
  -> String
  -> Array WorkerSpec
  -> Effect String
foreign import packageCliBinary :: String -> String -> String -> Effect String
foreign import maybeRunBundledCliOrDaemon :: Effect Int
foreign import copyDirContents :: String -> String -> Effect Unit
foreign import pingEndpoint :: String -> String -> Effect { ok :: Boolean, message :: String }
foreign import checkManifestHealth :: String -> Effect { ok :: Boolean, message :: String }
foreign import runCommand :: String -> Array String -> String -> Effect ExecResult
foreign import runCommandsParallel
  :: Array { name :: String, cmd :: String, args :: Array String, workDir :: String }
  -> Effect (Array { name :: String, code :: Int, stdout :: String, stderr :: String })
foreign import supervise
  :: String
  -> String
  -> Array { key :: String, value :: String }
  -> Array WorkerSpec
  -> Array String
  -> Effect Int
foreign import serveBuiltManifest
  :: String
  -> String
  -> String
  -> String
  -> Array String
  -> Effect Int
foreign import serveCliManifest
  :: String
  -> String
  -> Array String
  -> Effect Int
foreign import devWatch
  :: String
  -> String
  -> String
  -> Effect Int
foreign import exitCode :: Int -> Effect Unit
