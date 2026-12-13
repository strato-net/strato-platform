{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeSynonymInstances #-}

-- | Import paths resolve relative to the importing file, as solid-vm-cli
-- sees them: files named on the command line are in the source map under
-- the names typed, and every other import is read from disk relative to
-- the working directory.
module ImportPathSpec where

import Blockchain.SolidVM.CodeCollectionDB (CompilationError, compileSource, runMemCompilerT)
import qualified Control.Monad.Change.Alter as A
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Reader (Reader, ask, runReader)
import Control.Monad.Trans.State.Strict (StateT, modify', runStateT)
import qualified Data.List as L
import Data.Map (Map)
import qualified Data.Map as M
import Data.Text (Text)
import qualified Data.Text as T
import SolidVM.Model.CodeCollection (CodeCollection, CodeCollectionF (..))
import Test.Hspec

-- | An in-memory working directory. Like solid-vm-cli it reads any file
-- that is not in the source map, by the resolved name, and fails with the
-- CLI's message when there is no such file. It records every name read.
newtype Disk a = Disk (StateT [FilePath] (Reader (Map FilePath Text)) a)
  deriving (Functor, Applicative, Monad)

instance A.Selectable FilePath (Either String String) Disk where
  select _ fp = Disk $ do
    modify' (fp :)
    files <- lift ask
    pure . Just $ case M.lookup fp files of
      Nothing -> Left $ "Could not find file by name of " <> fp
      Just contents -> Right $ T.unpack contents

compileOnDisk :: Map FilePath Text -> Map Text Text -> (Either CompilationError CodeCollection, [FilePath])
compileOnDisk disk srcs =
  let Disk m = runMemCompilerT $ compileSource True True srcs
   in runReader (runStateT m []) disk

-- | Compile a source map alone, as the node does: imports that are not in
-- the map are never read from anywhere.
compileMapOnly :: Map Text Text -> IO (Either CompilationError CodeCollection)
compileMapOnly = runMemCompilerT . compileSource True True

shouldDefine :: Either CompilationError CodeCollection -> [Text] -> Expectation
shouldDefine eCC names = case eCC of
  Left e -> expectationFailure $ "compilation failed: " ++ show e
  Right cc -> M.keys (_contracts cc) `shouldMatchList` names

shouldRead :: [FilePath] -> [FilePath] -> Expectation
shouldRead reads' expected = L.sort reads' `shouldBe` L.sort expected

spec :: Spec
spec = describe "SolidVM import paths" $ do
  describe "relative to the importing file, climbing above its directory" $ do
    it "resolves ../../ from a file one directory deep (solid-vm-cli test Lending/T.sol)" $ do
      let (eCC, reads') =
            compileOnDisk
              (M.fromList [("../concrete/C.sol", "contract C {}")])
              (M.fromList [("Lending/T.sol", "import \"../../concrete/C.sol\";\ncontract T is C {}")])
      eCC `shouldDefine` ["C", "T"]
      reads' `shouldRead` ["../concrete/C.sol"]

    it "keeps a leading ../ through a chain of imports (Pool.sol -> PriceOracle.sol -> Ownable.sol)" $ do
      let (eCC, reads') =
            compileOnDisk
              ( M.fromList
                  [ ("../Lending/PriceOracle.sol", "import \"../../abstract/Ownable.sol\";\ncontract PriceOracle is Ownable {}"),
                    ("../../abstract/Ownable.sol", "contract Ownable {}")
                  ]
              )
              (M.fromList [("Pool.sol", "import \"../Lending/PriceOracle.sol\";\ncontract Pool is PriceOracle {}")])
      eCC `shouldDefine` ["Ownable", "PriceOracle", "Pool"]
      reads' `shouldRead` ["../Lending/PriceOracle.sol", "../../abstract/Ownable.sol"]

    it "resolves a transitive import that climbs above the top (Pools/PoolFactory.sol -> Tokens/Token.sol)" $ do
      let (eCC, reads') =
            compileOnDisk
              ( M.fromList
                  [ ("Tokens/Token.sol", "import \"../../abstract/X.sol\";\ncontract Token is X {}"),
                    ("../abstract/X.sol", "contract X {}")
                  ]
              )
              (M.fromList [("Pools/PoolFactory.sol", "import \"../Tokens/Token.sol\";\ncontract PoolFactory is Token {}")])
      eCC `shouldDefine` ["X", "Token", "PoolFactory"]
      reads' `shouldRead` ["Tokens/Token.sol", "../abstract/X.sol"]

    it "resolves ../../ from a file two directories deep" $ do
      let (eCC, reads') =
            compileOnDisk
              (M.fromList [("lib/L.sol", "contract L {}")])
              (M.fromList [("a/b/Main.sol", "import \"../../lib/L.sol\";\ncontract Main is L {}")])
      eCC `shouldDefine` ["L", "Main"]
      reads' `shouldRead` ["lib/L.sol"]

    it "resolves braced and qualified imports the same way" $ do
      let (eCC, reads') =
            compileOnDisk
              ( M.fromList
                  [ ("../concrete/C.sol", "contract C {}"),
                    ("../concrete/D.sol", "contract D {}")
                  ]
              )
              ( M.fromList
                  [ ( "Lending/T.sol",
                      "import {C} from \"../../concrete/C.sol\";\nimport \"../../concrete/D.sol\" as \"Q\";\ncontract T is C {}"
                    )
                  ]
              )
      eCC `shouldDefine` ["C", "D", "T"]
      reads' `shouldRead` ["../concrete/C.sol", "../concrete/D.sol"]

    it "does not climb above the root of an absolute file name" $ do
      let (eCC, reads') =
            compileOnDisk
              (M.fromList [("/y.sol", "contract Y {}")])
              (M.fromList [("/root/x.sol", "import \"../../../y.sol\";\ncontract X is Y {}")])
      eCC `shouldDefine` ["X", "Y"]
      reads' `shouldRead` ["/y.sol"]

  describe "normalisation" $ do
    it "drops ./ and folds a/../ in import paths" $ do
      let (eCC, reads') =
            compileOnDisk
              (M.fromList [("x.sol", "contract X {}"), ("b.sol", "contract B {}")])
              (M.fromList [("Main.sol", "import \"./x.sol\";\nimport \"a/../b.sol\";\ncontract Main is X, B {}")])
      eCC `shouldDefine` ["X", "B", "Main"]
      reads' `shouldRead` ["x.sol", "b.sol"]

    it "climbs from ./dir/file.sol as from dir/file.sol" $ do
      let (eCC, reads') =
            compileOnDisk
              (M.fromList [("../concrete/C.sol", "contract C {}")])
              (M.fromList [("./Lending/T.sol", "import \"../../concrete/C.sol\";\ncontract T is C {}")])
      eCC `shouldDefine` ["C", "T"]
      reads' `shouldRead` ["../concrete/C.sol"]

    it "loads a file reached through two spellings once" $ do
      let lib = "contract L {}"
          (eCC, reads') =
            compileOnDisk
              ( M.fromList
                  [ ("lib/L.sol", lib),
                    -- On a real disk this is the same file as lib/L.sol.
                    ("sub/x/../../lib/L.sol", lib),
                    ("sub/S.sol", "import \"x/../../lib/L.sol\";\ncontract S is L {}")
                  ]
              )
              (M.fromList [("Main.sol", "import \"lib/L.sol\";\nimport \"sub/S.sol\";\ncontract Main is S {}")])
      eCC `shouldDefine` ["L", "S", "Main"]
      reads' `shouldRead` ["lib/L.sol", "sub/S.sol"]

    it "matches the key of a file that is also in the source map" $ do
      let (eCC, reads') =
            compileOnDisk
              M.empty
              ( M.fromList
                  [ ("Lending/T.sol", "import \"../../concrete/C.sol\";\ncontract T is C {}"),
                    ("Lending/U.sol", "import \"../../concrete/C.sol\";\ncontract U is C {}"),
                    ("../concrete/C.sol", "contract C {}")
                  ]
              )
      eCC `shouldDefine` ["C", "T", "U"]
      reads' `shouldRead` []

  describe "imports that already resolved" $ do
    it "resolves ./x, x, ../x and /x to the same names as before" $ do
      let (eCC, reads') =
            compileOnDisk
              ( M.fromList
                  [ ("dir/a.sol", "contract A {}"),
                    ("dir/b.sol", "contract B {}"),
                    ("c.sol", "contract C {}"),
                    ("/abs/d.sol", "contract D {}")
                  ]
              )
              ( M.fromList
                  [ ( "dir/Main.sol",
                      "import \"./a.sol\";\nimport \"b.sol\";\nimport \"../c.sol\";\nimport \"/abs/d.sol\";\ncontract Main is A, B, C, D {}"
                    )
                  ]
              )
      eCC `shouldDefine` ["A", "B", "C", "D", "Main"]
      reads' `shouldRead` ["dir/a.sol", "dir/b.sol", "c.sol", "/abs/d.sol"]

    it "keeps the ./ of an importing file named ./x" $ do
      let (eCC, reads') =
            compileOnDisk
              (M.fromList [("./b.sol", "contract B {}"), ("./c.sol", "contract C {}")])
              (M.fromList [("./a.sol", "import \"b.sol\";\nimport \"./c.sol\";\ncontract A is B, C {}")])
      eCC `shouldDefine` ["A", "B", "C"]
      reads' `shouldRead` ["./b.sol", "./c.sol"]

    it "resolves ../x from a file with no directory to ../x" $ do
      let (eCC, reads') =
            compileOnDisk
              (M.fromList [("../y.sol", "contract Y {}")])
              (M.fromList [("x.sol", "import \"../y.sol\";\ncontract X is Y {}")])
      eCC `shouldDefine` ["X", "Y"]
      reads' `shouldRead` ["../y.sol"]

  -- Braced imports, because a Simple import that does not resolve is
  -- skipped silently here, while a braced one fails.
  describe "source map only (as on the node)" $ do
    it "resolves an import that climbs above the top to a key in the map" $ do
      eCC <-
        compileMapOnly $
          M.fromList
            [ ("Lending/T.sol", "import {C} from \"../../concrete/C.sol\";\ncontract T is C {}"),
              ("../concrete/C.sol", "contract C {}")
            ]
      eCC `shouldDefine` ["C", "T"]

    it "keeps a leading ../ through a chain of files in the map" $ do
      eCC <-
        compileMapOnly $
          M.fromList
            [ ("Pool.sol", "import {PriceOracle} from \"../Lending/PriceOracle.sol\";\ncontract Pool is PriceOracle {}"),
              ("../Lending/PriceOracle.sol", "import {Ownable} from \"../../abstract/Ownable.sol\";\ncontract PriceOracle is Ownable {}"),
              ("../../abstract/Ownable.sol", "contract Ownable {}")
            ]
      eCC `shouldDefine` ["Ownable", "PriceOracle", "Pool"]

    it "resolves imports between ./-prefixed keys to those keys" $ do
      eCC <-
        compileMapOnly $
          M.fromList
            [ ("./a.sol", "import {B} from \"./b.sol\";\nimport {C} from \"c.sol\";\ncontract A is B, C {}"),
              ("./b.sol", "contract B {}"),
              ("./c.sol", "contract C {}")
            ]
      eCC `shouldDefine` ["A", "B", "C"]

    it "prefers the ./-prefixed key when both spellings are keys" $ do
      eCC <-
        compileMapOnly $
          M.fromList
            [ ("./a.sol", "import {B} from \"b.sol\";\ncontract A is B {}"),
              ("./b.sol", "contract B {}"),
              ("b.sol", "contract Other {}")
            ]
      eCC `shouldDefine` ["A", "B", "Other"]

    it "resolves imports to keys spelled with a/../ or //" $ do
      eCC <-
        compileMapOnly $
          M.fromList
            [ ("dir/Main.sol", "import {B} from \"sub/../b.sol\";\nimport {C} from \"c//C.sol\";\ncontract Main is B, C {}"),
              ("dir/sub/../b.sol", "contract B {}"),
              ("dir/c//C.sol", "contract C {}")
            ]
      eCC `shouldDefine` ["B", "C", "Main"]
