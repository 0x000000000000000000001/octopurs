module JsDuration (parseDurationMs, formatDurationLong) where

foreign import parseDurationMs :: String -> Int
foreign import formatDurationLong :: Int -> String
