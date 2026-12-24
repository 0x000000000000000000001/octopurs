module Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Effect.Exception (throw)
import GoHash as GoHash
import JsDuration as JsDuration
import Octo (Go, JS, PHP, Rust, call, liftEffect, runMain)
import PhpSlug as PhpSlug
import RustChecksum as RustChecksum

main :: Effect Unit
main = runMain @Go do
  let title = "Héllo Wörld: Polyglot PureScript 2026!"
  let ttlExpr = "2d"

  -- 1. Go runtime (go.mod -> github.com/cespare/xxhash/v2)
  let goDigest = GoHash.xxhash64Hex title

  -- 2. Rust runtime (Cargo.toml -> crc32fast)
  rustCrc <- call @Rust (pure (RustChecksum.crc32Hex title))

  -- 3. Node.js runtime (package.json -> ms)
  jsInfo <- call @JS do
    let parsedMs = JsDuration.parseDurationMs ttlExpr
    let pretty = JsDuration.formatDurationLong parsedMs
    pure { parsedMs, pretty }

  -- 4. PHP runtime (composer.json -> cocur/slugify) calling Rust directly over UDS
  phpMesh <- call @PHP do
    let slug = PhpSlug.slugify title
    slugCrc <- call @Rust (pure (RustChecksum.crc32Hex slug))
    pure { slug, slugCrc }

  liftEffect do
    when (phpMesh.slug /= "hello-woerld-polyglot-purescript-2026")
      (throw ("unexpected PHP slug: " <> phpMesh.slug))
    when (jsInfo.parsedMs /= 172800000 || jsInfo.pretty /= "2 days")
      (throw ("unexpected Node.js ms result: " <> show jsInfo.parsedMs <> " / " <> jsInfo.pretty))

    log ("Input text: " <> show title)
    log ("Here is the result of a function executed in the Go runtime (go.mod / github.com/cespare/xxhash/v2): xxHash64 = " <> goDigest)
    log ("Here is the result of a function executed in the Rust runtime (Cargo.toml / crc32fast): crc32 = " <> rustCrc)
    log ("Here is the result of a function executed in the Node.js runtime (package.json / ms): ms(" <> show ttlExpr <> ") = " <> show jsInfo.parsedMs <> " ms (" <> jsInfo.pretty <> ")")
    log ("Here is the result of a function executed in the PHP runtime (composer.json / cocur/slugify): slugify = " <> show phpMesh.slug)
    log ("Here is the result of a direct PHP -> Rust UDS call: crc32(" <> show phpMesh.slug <> ") = " <> phpMesh.slugCrc)
    log "ECOSYSTEM_PACKAGES_OK"
