module Octo.Compiler.Host
  ( ExecResult
  , WorkerSpec
  , CopyPair
  , LocalJsExtractJob
  , FileWrite
  , TargetCount
  , KeyVal
  , OctoModSig
  , SplitCacheSlice
  , SplitCacheData
  , HashJob
  , HashWriteResult
  , ParBuildAndHashResult
  , DistStageConfig
  , PackBuilder
  , PackReader
  , PackWriteSummary
  , PackDirEntry
  , PackHeaderInfo
  , cliArgs
  , nowMs
  , getEnv
  , cwd
  , selfDir
  , selfStamp
  , fileStamp
  , realPath
  , removeAll
  , renameFile
  , writeFileUtf8
  , writeFileIfChanged
  , copyFileIfChanged
  , copyFileAtomic
  , hashFileSha256
  , ensureRelativeSymlink
  , computeRelPath
  , backupDirsIfExist
  , restoreBackedUpDirs
  , extractLocalJsModules
  , extractLocalJsBatch
  , fetchSpagoLock
  , readFileUtf8
  , fileExists
  , lookPath
  , releaseMemory
  , isNativeBinary
  , discoverSpagoGlobs
  , discoverPurerlGlobs
  , discoverTargetPackagePorts
  , filterCompatiblePackagePorts
  , fileContentsEqual
  , hashString
  , hashDirsPurs
  , copyOverlayWithDeps
  , resolvePythonBin
  , resolvePythonBinWithManifest
  , resolveRubyBin
  , rubySupportsYjit
  , rubyBundlerReady
  , scanFfiModuleDeps
  , scanAllFfiModuleDeps
  , checkNativeFfiPaths
  , checkNativeOrPurePursPaths
  , copyCoreFnBatch
  , writeFilesIfChangedBatch
  , writeFilesIfChangedBatchCount
  , hashFilesList
  , loadSplitCache
  , saveSplitCache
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
  , runCommandsAndHashParallel
  , supervise
  , serveBuiltManifest
  , serveCliManifest
  , devWatch
  , devWatchLib
  , exitCode
  , backendSupportsFlag
  , backendDaemonSocket
  , stopBackendDaemons
  , backendDaemonStatus
  , packBuilderNew
  , packBeginModule
  , packEndModule
  , packWriteU8
  , packWriteI32
  , packWriteF64
  , packWriteStr
  , packFinishToFile
  , packOpenFile
  , packHeaderInfoImpl
  , packSeekModule
  , packReadU8
  , packReadI32
  , packReadF64
  , packReadStr
  , packReaderError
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
  , maxMemoryMb :: Int
  }

type CopyPair =
  { src :: String
  , dst :: String
  }

type LocalJsExtractJob =
  { entryJsDir :: String
  , localModKeys :: Array String
  }

type FileWrite =
  { path :: String
  , content :: String
  }

type TargetCount =
  { target :: String
  , count :: Int
  }

type KeyVal =
  { k :: String
  , v :: String
  }

type OctoModSig =
  { modKey :: String
  , beforeNextOp :: Array TargetCount
  , beforeNextPubOp :: Array TargetCount
  , beforeNextPush :: Int
  , beforeCodecNextId :: Int
  , beforeEncMap :: Array KeyVal
  , beforeDecMap :: Array KeyVal
  , epSigHash :: String
  }

type SplitCacheSlice =
  { target :: String
  , entryModule :: String
  , isOrchestrator :: Boolean
  , isPublicGateway :: Boolean
  , hasEndpoints :: Boolean
  , jsSharedOnly :: Boolean
  , jsLocalModKeys :: Array String
  , libOps :: Array KeyVal
  , modKeys :: Array String
  , trimmedModKeys :: Array String
  , ffiFiles :: Array String
  , ffiHash :: String
  }

type SplitCacheData =
  { ok :: Boolean
  , compilerStamp :: String
  , entryTarget :: String
  , serverTarget :: String
  , singleTarget :: String
  , entryModule :: String
  , schemaHash :: String
  , startOrder :: Array String
  , allModKeys :: Array String
  , modDigests :: Array KeyVal
  , octoModKeys :: Array String
  , wireAdtModKeys :: Array String
  , rewrittenModKeys :: Array String
  , trimmedModKeys :: Array String
  , octoModSigs :: Array OctoModSig
  , hints :: Array String
  , slices :: Array SplitCacheSlice
  }

type DistStageConfig =
  { projectDir :: String
  , buildDir :: String
  , distDir :: String
  , schemaHash :: String
  , trace :: Boolean
  , healthzAddr :: String
  , httpAddr :: String
  , cliDaemonTtl :: String
  , startup :: String
  , pushBroker :: String
  , shutdownGraceMs :: Int
  , nodeModulesDir :: String
  , packageJson :: String
  , composerJson :: String
  , phpAutoload :: String
  , pyprojectToml :: String
  , gemfile :: String
  , workers :: Array WorkerSpec
  }

type HashJob =
  { hashPath :: String
  , coreDir :: String
  , sliceKey :: String
  , extraFiles :: Array String
  }

type HashWriteResult =
  { hashPath :: String
  , hash :: String
  }

type ParBuildAndHashResult =
  { results :: Array { name :: String, code :: Int, stdout :: String, stderr :: String }
  , hashWrites :: Array HashWriteResult
  }

foreign import cliArgs :: Effect (Array String)
foreign import nowMs :: Effect Int
foreign import getEnv :: String -> Effect String
foreign import cwd :: Effect String
foreign import selfDir :: Effect String
foreign import selfStamp :: Effect String
foreign import fileStamp :: String -> Effect String
foreign import realPath :: String -> Effect String
foreign import removeAll :: String -> Effect Unit
foreign import renameFile :: String -> String -> Effect Unit
foreign import writeFileUtf8 :: String -> String -> Effect Unit
foreign import writeFileIfChanged :: String -> String -> Effect Boolean
foreign import copyFileIfChanged :: String -> String -> Effect Boolean
foreign import copyFileAtomic :: String -> String -> Effect String
foreign import hashFileSha256 :: String -> Effect String
foreign import ensureRelativeSymlink :: String -> String -> Effect String
foreign import computeRelPath :: String -> String -> Effect String
foreign import backupDirsIfExist :: String -> Array String -> Effect String
foreign import restoreBackedUpDirs :: String -> Array String -> Effect Unit
foreign import extractLocalJsModules :: String -> String -> Array String -> Effect String
foreign import extractLocalJsBatch :: String -> Array LocalJsExtractJob -> Array String -> Effect String
foreign import fetchSpagoLock :: String -> Effect ExecResult
foreign import readFileUtf8 :: String -> Effect String
foreign import fileExists :: String -> Effect Boolean
foreign import lookPath :: String -> Effect String
foreign import releaseMemory :: Effect Unit
foreign import isNativeBinary :: String -> Effect Boolean
foreign import discoverSpagoGlobs :: String -> Effect (Array String)
foreign import discoverPurerlGlobs :: String -> Array String -> Effect (Array String)
foreign import discoverTargetPackagePorts :: Array String -> String -> String -> Effect (Array KeyVal)
foreign import filterCompatiblePackagePorts :: Array String -> Array KeyVal -> Effect (Array KeyVal)
foreign import fileContentsEqual :: String -> String -> Effect Boolean
foreign import hashString :: String -> Effect String
foreign import hashDirsPurs :: Array String -> Effect String
foreign import copyOverlayWithDeps :: String -> String -> Array String -> Array String -> Effect (Array String)
foreign import resolvePythonBin :: String -> Effect String
foreign import resolvePythonBinWithManifest :: String -> String -> Effect String
foreign import resolveRubyBin :: Effect String
foreign import rubySupportsYjit :: String -> Effect Boolean
foreign import rubyBundlerReady :: String -> String -> Effect Boolean
foreign import scanFfiModuleDeps :: String -> Effect (Array String)
foreign import scanAllFfiModuleDeps :: Array String -> Effect (Array (Array String))
foreign import checkNativeFfiPaths :: String -> Array String -> Effect (Array Boolean)
foreign import checkNativeOrPurePursPaths :: String -> Array String -> Effect (Array Boolean)
foreign import copyCoreFnBatch :: Array CopyPair -> Effect Unit
foreign import writeFilesIfChangedBatch :: Array FileWrite -> Effect Unit
foreign import writeFilesIfChangedBatchCount :: Array FileWrite -> Effect Int
foreign import hashFilesList :: Array String -> Effect String
foreign import loadSplitCache :: String -> Effect SplitCacheData
foreign import saveSplitCache :: String -> SplitCacheData -> Effect Unit
foreign import projectUsesAff :: String -> Effect Boolean
foreign import hashTargetSlice :: String -> String -> Array String -> Effect String
foreign import stageGoMod :: String -> String -> Effect String
foreign import stageDistDir :: DistStageConfig -> Effect String
foreign import packageCliBinary :: String -> String -> String -> Effect String
foreign import maybeRunBundledCliOrDaemon :: Effect Int
foreign import copyDirContents :: String -> String -> Effect Unit
foreign import pingEndpoint :: String -> String -> Effect { ok :: Boolean, message :: String }
foreign import checkManifestHealth :: String -> Effect { ok :: Boolean, message :: String }
foreign import runCommand :: String -> Array String -> String -> Effect ExecResult
foreign import runCommandsParallel
  :: Array { name :: String, cmd :: String, args :: Array String, workDir :: String, env :: Array KeyVal }
  -> Effect (Array { name :: String, code :: Int, stdout :: String, stderr :: String })
foreign import runCommandsAndHashParallel
  :: Array { name :: String, cmd :: String, args :: Array String, workDir :: String, env :: Array KeyVal }
  -> Array HashJob
  -> Effect ParBuildAndHashResult
foreign import supervise
  :: String
  -> String
  -> Int
  -> Array { key :: String, value :: String }
  -> Array WorkerSpec
  -> Array String
  -> Effect Int
foreign import serveBuiltManifest
  :: String
  -> String
  -> String
  -> String
  -> String
  -> Int
  -> Array String
  -> Effect Int
foreign import serveCliManifest
  :: String
  -> String
  -> String
  -> Int
  -> Array String
  -> Effect Int
foreign import devWatch
  :: String
  -> String
  -> String
  -> String
  -> Array String
  -> Array String
  -> Effect Int
foreign import devWatchLib
  :: String
  -> String
  -> Array String
  -> Array String
  -> Array String
  -> Effect Int
foreign import exitCode :: Int -> Effect Unit

foreign import data PackBuilder :: Type
foreign import data PackReader :: Type

type PackWriteSummary =
  { bytes :: Int
  , modules :: Int
  , strings :: Int
  , sliceHash :: String
  }

type PackDirEntry =
  { name :: String
  , path :: String
  , hash :: String
  , offset :: Int
  , length :: Int
  }

type PackHeaderInfo =
  { ok :: Boolean
  , error :: String
  , version :: Int
  , flags :: Int
  , moduleCount :: Int
  , strtabOff :: Int
  , fileBytes :: Int
  , entries :: Array PackDirEntry
  }

foreign import backendSupportsFlag :: String -> String -> Effect Boolean
foreign import backendDaemonSocket :: String -> String -> Effect String
foreign import stopBackendDaemons :: String -> Array KeyVal -> Effect Int
foreign import backendDaemonStatus :: String -> Array KeyVal -> Effect String

foreign import packBuilderNew :: Effect PackBuilder
foreign import packBeginModule :: PackBuilder -> String -> String -> Effect Unit
foreign import packEndModule :: PackBuilder -> Effect Unit
foreign import packWriteU8 :: PackBuilder -> Int -> Effect Unit
foreign import packWriteI32 :: PackBuilder -> Int -> Effect Unit
foreign import packWriteF64 :: PackBuilder -> Number -> Effect Unit
foreign import packWriteStr :: PackBuilder -> String -> Effect Unit
foreign import packFinishToFile :: PackBuilder -> String -> Effect PackWriteSummary
foreign import packOpenFile :: String -> Effect PackReader
foreign import packHeaderInfoImpl :: PackReader -> Effect PackHeaderInfo
foreign import packSeekModule :: PackReader -> Int -> Effect Boolean
foreign import packReadU8 :: PackReader -> Effect Int
foreign import packReadI32 :: PackReader -> Effect Int
foreign import packReadF64 :: PackReader -> Effect Number
foreign import packReadStr :: PackReader -> Effect String
foreign import packReaderError :: PackReader -> Effect String
