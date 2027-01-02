module Octo.Compiler.Target
  ( Target(..)
  , allTargets
  , targetName
  , targetEnvSuffix
  , targetModuleSuffix
  , workerModuleName
  , parseTarget
  , canServePublicGateway
  , publicGatewayWhitelistLabel
  , targetFromCoreFnType
  , targetFromCoreFnTypeWithServer
  , isServerTagType
  , extractOnType
  , extractOnTypeWithServer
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
  | TargetErl
  | TargetPython
  | TargetJava
  | TargetDotNet
  | TargetRuby
  | TargetBrowser
  | TargetWGSL

derive instance Eq Target
derive instance Ord Target

instance Show Target where
  show = targetName

allTargets :: Array Target
allTargets = [ TargetGo, TargetRust, TargetJS, TargetPHP, TargetErl, TargetPython, TargetJava, TargetDotNet, TargetRuby, TargetBrowser, TargetWGSL ]

targetName :: Target -> String
targetName = case _ of
  TargetGo -> "go"
  TargetRust -> "rust"
  TargetJS -> "js"
  TargetPHP -> "php"
  TargetErl -> "erlang"
  TargetPython -> "python"
  TargetJava -> "java"
  TargetDotNet -> "dotnet"
  TargetRuby -> "ruby"
  TargetBrowser -> "browser"
  TargetWGSL -> "wgsl"

targetEnvSuffix :: Target -> String
targetEnvSuffix = case _ of
  TargetGo -> "GO"
  TargetRust -> "RUST"
  TargetJS -> "JS"
  TargetPHP -> "PHP"
  TargetErl -> "ERLANG"
  TargetPython -> "PYTHON"
  TargetJava -> "JAVA"
  TargetDotNet -> "DOTNET"
  TargetRuby -> "RUBY"
  TargetBrowser -> "BROWSER"
  TargetWGSL -> "WGSL"

targetModuleSuffix :: Target -> String
targetModuleSuffix = case _ of
  TargetGo -> "Go"
  TargetRust -> "Rust"
  TargetJS -> "JS"
  TargetPHP -> "PHP"
  TargetErl -> "Erlang"
  TargetPython -> "Python"
  TargetJava -> "Java"
  TargetDotNet -> "DotNet"
  TargetRuby -> "Ruby"
  TargetBrowser -> "Browser"
  TargetWGSL -> "Wgsl"

workerModuleName :: Target -> ModuleName
workerModuleName t = [ "Octo", "Gen", "Worker" <> targetModuleSuffix t ]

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
  "erlang" -> Just TargetErl
  "erl" -> Just TargetErl
  "purerl" -> Just TargetErl
  "beam" -> Just TargetErl
  "python" -> Just TargetPython
  "py" -> Just TargetPython
  "pypurs" -> Just TargetPython
  "java" -> Just TargetJava
  "jvm" -> Just TargetJava
  "javapurs" -> Just TargetJava
  "dotnet" -> Just TargetDotNet
  "csharp" -> Just TargetDotNet
  "cs" -> Just TargetDotNet
  "fsharp" -> Just TargetDotNet
  "fs" -> Just TargetDotNet
  "sharpurs" -> Just TargetDotNet
  "ruby" -> Just TargetRuby
  "rb" -> Just TargetRuby
  "puruby" -> Just TargetRuby
  "rails" -> Just TargetRuby
  "browser" -> Just TargetBrowser
  "web" -> Just TargetBrowser
  "wgsl" -> Just TargetWGSL
  "purwgsl" -> Just TargetWGSL
  "gpu" -> Just TargetWGSL
  _ -> Nothing

-- | Explicit whitelist of runtimes allowed to expose public HTTP/WebSocket
-- | endpoints directly to untrusted Browser callers.
canServePublicGateway :: Target -> Boolean
canServePublicGateway = case _ of
  TargetGo -> true
  TargetRust -> true
  TargetJS -> true
  TargetPHP -> false
  TargetErl -> false
  TargetPython -> false
  TargetJava -> false
  TargetDotNet -> false
  TargetRuby -> false
  TargetBrowser -> false
  TargetWGSL -> false

publicGatewayWhitelistLabel :: String
publicGatewayWhitelistLabel = "@Go, @Rust, or @JS"

isServerTagType :: CoreFnType -> Boolean
isServerTagType = case _ of
  CFAdt [ "Octo", "Server" ] [] -> true
  _ -> false

targetFromCoreFnType :: CoreFnType -> Maybe Target
targetFromCoreFnType = case _ of
  CFAdt [ "Octo", "Go" ] [] -> Just TargetGo
  CFAdt [ "Octo", "Rust" ] [] -> Just TargetRust
  CFAdt [ "Octo", "JS" ] [] -> Just TargetJS
  CFAdt [ "Octo", "PHP" ] [] -> Just TargetPHP
  CFAdt [ "Octo", "Erlang" ] [] -> Just TargetErl
  CFAdt [ "Octo", "Python" ] [] -> Just TargetPython
  CFAdt [ "Octo", "Java" ] [] -> Just TargetJava
  CFAdt [ "Octo", "DotNet" ] [] -> Just TargetDotNet
  CFAdt [ "Octo", "Ruby" ] [] -> Just TargetRuby
  CFAdt [ "Octo", "Browser" ] [] -> Just TargetBrowser
  CFAdt [ "Octo", "WGSL" ] [] -> Just TargetWGSL
  _ -> Nothing

targetFromCoreFnTypeWithServer :: Target -> CoreFnType -> Maybe Target
targetFromCoreFnTypeWithServer serverTarget ty =
  if isServerTagType ty then Just serverTarget
  else targetFromCoreFnType ty

targetToCoreFnType :: Target -> CoreFnType
targetToCoreFnType = case _ of
  TargetGo -> CFAdt [ "Octo", "Go" ] []
  TargetRust -> CFAdt [ "Octo", "Rust" ] []
  TargetJS -> CFAdt [ "Octo", "JS" ] []
  TargetPHP -> CFAdt [ "Octo", "PHP" ] []
  TargetErl -> CFAdt [ "Octo", "Erlang" ] []
  TargetPython -> CFAdt [ "Octo", "Python" ] []
  TargetJava -> CFAdt [ "Octo", "Java" ] []
  TargetDotNet -> CFAdt [ "Octo", "DotNet" ] []
  TargetRuby -> CFAdt [ "Octo", "Ruby" ] []
  TargetBrowser -> CFAdt [ "Octo", "Browser" ] []
  TargetWGSL -> CFAdt [ "Octo", "WGSL" ] []

extractOnType :: CoreFnType -> Maybe { target :: Target, resultType :: CoreFnType }
extractOnType = extractOnTypeWithServer TargetGo

extractOnTypeWithServer :: Target -> CoreFnType -> Maybe { target :: Target, resultType :: CoreFnType }
extractOnTypeWithServer serverTarget = case _ of
  CFAdt [ "Octo", "On" ] [ tgtTy, retTy ] ->
    map (\target -> { target, resultType: retTy }) (targetFromCoreFnTypeWithServer serverTarget tgtTy)
  _ -> Nothing
