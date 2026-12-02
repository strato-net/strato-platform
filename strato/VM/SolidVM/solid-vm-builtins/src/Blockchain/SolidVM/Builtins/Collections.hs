
module Blockchain.SolidVM.Builtins.Collections (identity, variadic, stringConcat) where


identity :: a -> a
identity = id

variadic :: [a] -> [a]
variadic = id

stringConcat :: [String] -> String
stringConcat = concat
