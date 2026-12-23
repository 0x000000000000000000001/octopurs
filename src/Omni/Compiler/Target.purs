module Omni.Compiler.Target
  ( Target(..)
  , allTargets
  , targetName
  , targetEnvSuffix
  , targetModuleSuffix
  , workerModuleName
  , parseTarget
  , targetFromCoreFnType
  , extractOnType
  , targetToCoreFnType
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.String as String
import Mu.CoreFn.Types (CoreFnType(..), ModuleName)

data Target
  = TargetGo
  | TargetRust
  | TargetJS
  | TargetPHP
  | TargetBrowser
  | TargetWGSL

derive instance Eq Target
derive instance Ord Target

instance Show Target where
  show = targetName

allTargets :: Array Target
allTargets = [ TargetGo, TargetRust, TargetJS, TargetPHP, TargetBrowser, TargetWGSL ]

targetName :: Target -> String
targetName = case _ of
  TargetGo -> "go"
  TargetRust -> "rust"
  TargetJS -> "js"
  TargetPHP -> "php"
  TargetBrowser -> "browser"
  TargetWGSL -> "wgsl"

targetEnvSuffix :: Target -> String
targetEnvSuffix = case _ of
  TargetGo -> "GO"
  TargetRust -> "RUST"
  TargetJS -> "JS"
  TargetPHP -> "PHP"
  TargetBrowser -> "BROWSER"
  TargetWGSL -> "WGSL"

targetModuleSuffix :: Target -> String
targetModuleSuffix = case _ of
  TargetGo -> "Go"
  TargetRust -> "Rust"
  TargetJS -> "JS"
  TargetPHP -> "PHP"
  TargetBrowser -> "Browser"
  TargetWGSL -> "Wgsl"

workerModuleName :: Target -> ModuleName
workerModuleName t = [ "Omni", "Gen", "Worker" <> targetModuleSuffix t ]

parseTarget :: String -> Maybe Target
parseTarget s = case String.toLower (String.trim s) of
  "go" -> Just TargetGo
  "gopurs" -> Just TargetGo
  "rust" -> Just TargetRust
  "purust" -> Just TargetRust
  "js" -> Just TargetJS
  "purjs" -> Just TargetJS
  "node" -> Just TargetJS
  "php" -> Just TargetPHP
  "phpurs" -> Just TargetPHP
  "browser" -> Just TargetBrowser
  "web" -> Just TargetBrowser
  "wgsl" -> Just TargetWGSL
  "purwgsl" -> Just TargetWGSL
  "gpu" -> Just TargetWGSL
  _ -> Nothing

targetFromCoreFnType :: CoreFnType -> Maybe Target
targetFromCoreFnType = case _ of
  CFAdt [ "Omni", "Go" ] [] -> Just TargetGo
  CFAdt [ "Omni", "Rust" ] [] -> Just TargetRust
  CFAdt [ "Omni", "JS" ] [] -> Just TargetJS
  CFAdt [ "Omni", "PHP" ] [] -> Just TargetPHP
  CFAdt [ "Omni", "Browser" ] [] -> Just TargetBrowser
  CFAdt [ "Omni", "WGSL" ] [] -> Just TargetWGSL
  _ -> Nothing

targetToCoreFnType :: Target -> CoreFnType
targetToCoreFnType = case _ of
  TargetGo -> CFAdt [ "Omni", "Go" ] []
  TargetRust -> CFAdt [ "Omni", "Rust" ] []
  TargetJS -> CFAdt [ "Omni", "JS" ] []
  TargetPHP -> CFAdt [ "Omni", "PHP" ] []
  TargetBrowser -> CFAdt [ "Omni", "Browser" ] []
  TargetWGSL -> CFAdt [ "Omni", "WGSL" ] []

extractOnType :: CoreFnType -> Maybe { target :: Target, resultType :: CoreFnType }
extractOnType = case _ of
  CFAdt [ "Omni", "On" ] [ tgtTy, retTy ] ->
    map (\target -> { target, resultType: retTy }) (targetFromCoreFnType tgtTy)
  _ -> Nothing
