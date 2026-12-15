{-# LANGUAGE OverloadedStrings #-}

module StorageCopyForkSpec (spec) where

import BlockApps.Logging (runLogging)
import qualified Blockchain.Data.BlockHeader as Header
import Blockchain.EthConf (ethConf, networkConfig, networkID)
import Blockchain.Forks
import Blockchain.SolidVM.Simple hiding (name)
import Blockchain.Strato.Model.Address (Address)
import Blockchain.VMContext (ContextM, runMemContextM)
import Control.Lens
import Control.Monad (forM_)
import Control.Monad.Composable.Base (runEff)
import Control.Monad.IO.Class (liftIO)
import Data.List (isInfixOf)
import Data.Maybe (isJust)
import qualified Data.Text as T
import SolidVM.Model.Value (Value (SIntegral))
import Test.Hspec

runContext :: ContextM a -> IO a
runContext = fmap fst . runEff . runLogging . runMemContextM (const $ pure Nothing) Nothing

atHeight :: Integer -> SolidVMTxArgs -> SolidVMTxArgs
atHeight height = argsBlockData %~ (\header -> header {Header.number = height})

-- Every probe returns a uint and runs on a fresh deployment; nothing writes the
-- slots named zero, off, none, empty, first or h.
probe :: T.Text
probe = T.unlines
  [ "struct G { uint a; uint b; }"
  , "library Ops {"
  , "  enum F { X, Y }"
  , "  struct U { uint a; F f; }"
  , "  function setY(U storage u) internal { u.f = F.Y; }"
  , "  function snapshot(G storage s) internal returns (uint) { G memory c = s; s.a = 5; return c.a; }"
  , "  function zeroCopy(G storage s, G storage t) internal { s.a = t.a; }"
  , "}"
  , "contract Lib { struct T { uint a; } struct O { T inner; } }"
  , "contract Ctor { uint[] arr; uint public result; constructor(uint[] memory p) { arr.push(1); p = arr; arr[0] = 5; result = p[0]; } }"
  , "contract Keyed { mapping(bytes32 => uint) public counts; mapping(Keyed => uint) public byContract; function set(bytes32 k, uint v) { counts[k] = v; } }"
  , "contract Probe {"
  , "  enum E { A, B }"
  , "  struct S { uint a; uint b; }"
  , "  struct L { uint a; uint[] xs; }"
  , "  struct W { S inner; }"
  , "  uint a; uint zero; uint four;"
  , "  bool on; bool off; address who; address none; string word; string empty;"
  , "  E e; E first; bytes32 h;"
  , "  S p; S q; S r; L l; L k; uint[3] fixedArr;"
  , "  struct F { uint[3] xs; }"
  , "  Lib.T lt; Lib.O lo; F f1; F f2; uint[3] fixedArr2;"
  , "  G g; G g2; Ops.U ot; uint[0][1000000] hollow;"
  , "  modifier bump() { _; q.a = 5; }"
  , "  mapping(uint => S) ms;"
  , "  mapping(uint => uint) m;"
  , "  uint[] arr; uint[] arr2;"
  , "  function scalar() returns (uint) { a = 5; a = zero; return a; }"
  , "  function local() returns (uint) { uint x = zero; zero = 9; return x; }"
  , "  function mapped() returns (uint) { m[1] = 7; m[1] = m[2]; return m[1]; }"
  , "  function boolean() returns (uint) { on = true; on = off; return on ? 1 : 0; }"
  , "  function addr() returns (uint) { who = address(0x1234); who = none; return who == address(0) ? 0 : 1; }"
  , "  function text() returns (uint) { word = \"hi\"; word = empty; return word == \"hi\" ? 1 : 0; }"
  , "  function enumeration() returns (uint) { e = E.B; e = first; return e == E.A ? 0 : 1; }"
  , "  function zeroBytes() returns (uint) { return h == bytes32(0) ? 1 : 0; }"
  , "  function structZeroField() returns (uint) { p.a = 1; p.b = 2; q.a = 3; p = q; return p.a * 10 + p.b; }"
  , "  function structNested() returns (uint) { l.a = 1; l.xs.push(8); k.a = 2; k.xs.push(3); k.xs.push(4); l = k; return l.a * 100 + l.xs.length * 10 + l.xs[0]; }"
  , "  function written() returns (uint) { four = 4; a = four; return a; }"
  , "  function arrayCopy() returns (uint) { arr.push(1); arr.push(2); arr2 = arr; return arr2.length * 10 + arr2[1]; }"
  , "  function _param(S memory s) internal returns (uint) { q.a = 5; return s.a; }"
  , "  function _write(S memory s) internal { s.a = 9; }"
  , "  function _one() internal returns (S memory) { return q; }"
  , "  function _two() internal returns (S memory, S memory) { return (q, r); }"
  , "  function memoryStruct() returns (uint) { q.a = 1; S memory c = q; q.a = 5; return c.a; }"
  , "  function memoryZeroStruct() returns (uint) { S memory c = q; q.a = 5; return c.a; }"
  , "  function memoryArray() returns (uint) { arr.push(1); uint[] memory c = arr; arr[0] = 5; return c[0]; }"
  , "  function memoryFixedArray() returns (uint) { fixedArr[1] = 7; uint[3] memory c = fixedArr; fixedArr[1] = 9; return c[1]; }"
  , "  function memoryNested() returns (uint) { k.xs.push(1); L memory c = k; k.xs[0] = 5; return c.xs[0]; }"
  , "  function memoryFromMapping() returns (uint) { ms[1].a = 1; S memory c = ms[1]; ms[1].a = 5; return c.a; }"
  , "  function memoryWrite() returns (uint) { q.a = 1; S memory c = q; c.a = 9; return q.a; }"
  , "  function memoryArrayWrite() returns (uint) { arr.push(1); uint[] memory c = arr; c[0] = 9; return arr[0]; }"
  , "  function memoryParam() returns (uint) { q.a = 1; return _param(q); }"
  , "  function memoryParamWrite() returns (uint) { q.a = 1; _write(q); return q.a; }"
  , "  function memoryReturn() returns (uint) { q.a = 1; S memory c = _one(); q.a = 5; return c.a; }"
  , "  function memoryReturns() returns (uint) { q.a = 1; r.a = 2; (S memory x, S memory y) = _two(); q.a = 5; r.a = 6; return x.a * 10 + y.a; }"
  , "  function storagePointer() returns (uint) { q.a = 1; S storage s = q; q.a = 5; s.b = 3; return s.a * 10 + q.b; }"
  , "  function lateStoragePointer() returns (uint) { S storage s; s = q; s.a = 5; return q.a; }"
  , "  function _reassign(S memory s) internal returns (uint) { s = q; q.a = 5; return s.a; }"
  , "  function _named() internal returns (S memory n) { n = q; q.a = 5; }"
  , "  function assignLocal() returns (uint) { q.a = 1; S memory c = S(0, 0); c = q; q.a = 5; return c.a; }"
  , "  function assignLocalWrite() returns (uint) { q.a = 1; S memory c = S(0, 0); c = q; c.a = 9; return q.a; }"
  , "  function assignUninitialized() returns (uint) { q.a = 1; S memory c; c = q; q.a = 5; return c.a; }"
  , "  function assignParam() returns (uint) { q.a = 1; S memory m = S(0, 0); return _reassign(m); }"
  , "  function assignNamedReturn() returns (uint) { q.a = 1; return _named().a; }"
  , "  function assignField() returns (uint) { q.a = 1; W memory w; w.inner = q; q.a = 5; return w.inner.a; }"
  , "  function assignElement() returns (uint) { q.a = 1; S[] memory list = new S[](1); list[0] = q; q.a = 5; return list[0].a; }"
  , "  function rebindStoragePointer() returns (uint) { S storage s = q; s = r; s.a = 6; return r.a * 10 + q.a; }"
  , "  function qualifiedMemory() returns (uint) { Lib.T storage s = lt; s.a = 1; Lib.T memory c = lt; c.a = 9; return s.a; }"
  , "  function qualifiedNested() returns (uint) { Lib.O storage s = lo; s.inner.a = 1; Lib.O memory c = lo; c.inner.a = 9; return s.inner.a; }"
  , "  function constructorCopy() returns (uint) { q.a = 1; W memory w = W(q); q.a = 5; return w.inner.a; }"
  , "  function literalCopy() returns (uint) { a = 1; uint[2] memory list = [a, a]; a = 5; return list[0]; }"
  , "  function tupleDeclaration() returns (uint) { q.a = 1; r.a = 2; (S memory x, S memory y) = (q, r); x.a = 9; y.a = 8; return q.a * 10 + r.a; }"
  , "  function tupleAssignment() returns (uint) { q.a = 1; r.a = 2; S memory x = S(0, 0); S memory y = S(0, 0); (x, y) = (q, r); q.a = 5; r.a = 6; return x.a * 10 + y.a; }"
  , "  function tupleStoragePointers() returns (uint) { S storage x = q; S storage y = r; (x, y) = (r, q); x.a = 7; return r.a; }"
  , "  function structFixedArray() returns (uint) { f1.xs[1] = 7; f2 = f1; return f2.xs[1]; }"
  , "  function fixedArrayCopy() returns (uint) { fixedArr[1] = 7; fixedArr2 = fixedArr; return fixedArr2[1]; }"
  , "  function _bumped() internal bump returns (S memory) { q.a = 1; return q; }"
  , "  function modifierReturn() returns (uint) { return _bumped().a; }"
  , "  function constructorParam() returns (uint) { uint[] memory p = new uint[](0); Ctor c = new Ctor(p); return c.result(); }"
  , "  function qualifiedEnum() returns (uint) { Ops.U memory c = ot; Ops.setY(ot); return uint(c.f) + 7; }"
  , "  function libraryCopy() returns (uint) { g.a = 1; return Ops.snapshot(g); }"
  , "  function libraryZero() returns (uint) { g.a = 4; Ops.zeroCopy(g, g2); return g.a; }"
  , "  function emptyCopy() returns (uint) { uint[0][1000000] memory c = hollow; return 1; }"
  , "  function _key() internal returns (bytes32) { uint n = 1; return keccak256(abi.encode(n)); }"
  , "  function bytes32Getter() returns (uint) { Keyed k = new Keyed(); k.set(_key(), 7); return k.counts(_key()); }"
  , "  function bytes32GetterUnset() returns (uint) { Keyed k = new Keyed(); return k.counts(_key()) + 3; }"
  , "  function unindexableGetter() returns (uint) { Keyed k = new Keyed(); k.byContract(k); return 1; }"
  , "}"
  ]

returned :: ExecResults -> Maybe Integer
returned result = case erReturnVal result of
  Just (SIntegral n) -> Just n
  _ -> Nothing

-- 'FailsWith' names text the exception shows.
data Outcome = Returns Integer | Fails | FailsWith String

-- What each probe returns after activation, and before it.
cases :: [(String, T.Text, Integer, Integer)]
cases =
  [ ("a zero scalar copied over a written one", "scalar", 0, 5)
  , ("a local initialized from a zero slot keeps zero when the slot changes", "local", 0, 9)
  , ("a zero mapping value copied over a written one", "mapped", 0, 7)
  , ("a false bool copied over true", "boolean", 0, 1)
  , ("a zero address copied over a written one", "addr", 0, 1)
  , ("an empty string copied over a written one", "text", 0, 1)
  , ("an enum's first value copied over another", "enumeration", 0, 1)
  , ("an unwritten bytes32 equals bytes32(0)", "zeroBytes", 1, 0)
  , ("a storage struct copied with a zero field", "structZeroField", 30, 12)
  , ("a storage struct copied with an array field", "structNested", 223, 118)
  , ("a written scalar copied", "written", 4, 4)
  , ("a storage array copied", "arrayCopy", 22, 22)
  , ("a memory struct initialized from storage", "memoryStruct", 1, 5)
  , ("a memory struct initialized from a zero storage struct", "memoryZeroStruct", 0, 5)
  , ("a memory array initialized from storage", "memoryArray", 1, 5)
  , ("a fixed-size memory array initialized from storage", "memoryFixedArray", 7, 9)
  , ("a memory struct's array field initialized from storage", "memoryNested", 1, 5)
  , ("a memory struct initialized from a mapping value", "memoryFromMapping", 1, 5)
  , ("a write to a memory struct copy leaves storage", "memoryWrite", 1, 9)
  , ("a write to a memory array copy leaves storage", "memoryArrayWrite", 1, 9)
  , ("a storage struct passed for a memory parameter", "memoryParam", 1, 5)
  , ("a write to a memory parameter leaves storage", "memoryParamWrite", 1, 9)
  , ("a storage struct returned as memory", "memoryReturn", 1, 5)
  , ("storage structs returned as memory in a tuple", "memoryReturns", 12, 56)
  , ("a storage pointer refers to storage", "storagePointer", 53, 53)
  , ("a storage pointer bound after its declaration refers to storage", "lateStoragePointer", 5, 5)
  , ("a storage struct assigned to a memory local", "assignLocal", 1, 5)
  , ("a write to a memory local assigned a storage struct leaves storage", "assignLocalWrite", 1, 9)
  , ("a storage struct assigned to a memory local declared without a value", "assignUninitialized", 1, 5)
  , ("a storage struct assigned to a memory parameter", "assignParam", 1, 5)
  , ("a storage struct assigned to a named memory return", "assignNamedReturn", 1, 5)
  , ("a storage struct assigned to a memory struct's field", "assignField", 1, 5)
  , ("a storage struct assigned to a memory array's element", "assignElement", 1, 5)
  , ("a storage pointer assigned another storage struct refers to it", "rebindStoragePointer", 60, 60)
  , ("a memory struct of another contract's type initialized from storage", "qualifiedMemory", 1, 9)
  , ("a struct field of another contract's struct type copied into memory", "qualifiedNested", 1, 9)
  , ("a storage struct passed to a struct constructor", "constructorCopy", 1, 5)
  , ("a storage value in an array literal", "literalCopy", 1, 5)
  , ("storage structs declared memory in a tuple", "tupleDeclaration", 12, 98)
  , ("storage structs assigned to memory locals in a tuple", "tupleAssignment", 12, 56)
  , ("storage pointers assigned in a tuple refer to storage", "tupleStoragePointers", 7, 7)
  , ("a storage struct copied with a fixed-size array field", "structFixedArray", 7, 0)
  , ("a fixed-size storage array copied", "fixedArrayCopy", 7, 0)
  , ("a storage struct returned as memory before a modifier changes it", "modifierReturn", 1, 5)
  , ("a storage array assigned to a constructor's memory parameter", "constructorParam", 1, 5)
  , ("a storage struct copied into memory in a library function", "libraryCopy", 1, 5)
  , ("a zero copied between storage structs in a library function", "libraryZero", 0, 4)
  , ("an enum field another contract declares copied into memory", "qualifiedEnum", 7, 8)
  , ("a bytes32-keyed public getter called from another contract reads its entry", "bytes32Getter", 7, 0)
  , ("a bytes32-keyed public getter reads an unset entry as zero", "bytes32GetterUnset", 3, 3)
  ]

-- A probe that fails on one side of activation.
failures :: [(String, T.Text, Outcome, Outcome)]
failures =
  [ ("copying storage into memory pays gas for every member", "emptyCopy", Fails, Returns 1)
  , ("a public getter given a key that cannot index", "unindexableGetter", FailsWith "invalid index", Returns 1)
  ]

spec :: Spec
spec = describe "storage-copy activation" $ do
  it "schedules the public networks and activates new networks at genesis" $ do
    storageCopyForkBlock heliumNetworkID `shouldBe` 1265000
    storageCopyForkBlock upquarkNetworkID `shouldBe` 1100000
    storageCopyForkBlock 7381244120123405172 `shouldBe` 10000
    storageCopyForkBlock 42 `shouldBe` 0

  -- Run in separate processes with STRATO_CONF for each network.
  let activation = storageCopyForkBlock (networkID $ networkConfig ethConf)
  it "switches exactly at the configured boundary" $ do
    isStorageCopyForkActive (activation - 1) `shouldBe` False
    isStorageCopyForkActive activation `shouldBe` True

  let boundaries = [("before", activation - 1, False), ("at", activation, True), ("after", activation + 1, True)]
  forM_ (filter (\(_, height, _) -> height >= 0) boundaries) $ \(label, height, active) ->
    forM_ ([(d, f, Returns fixed, Returns broken) | (d, f, fixed, broken) <- cases] ++ failures) $ \(description, function, fixed, broken) ->
      it (label ++ ": " ++ description) $ runContext $ do
        created <- create $ def & createNewAddress .~ 0x2000 & createContractName .~ "Probe"
          & createCode .~ Code probe & createArgs %~ atHeight height
        result <- call $ def & callCodeAddress .~ 0x2000 & callFuncName .~ function
          & callArgs %~ atHeight height & callArgs . argsSender .~ (0x1000 :: Address)
        liftIO $ do
          erException created `shouldBe` Nothing
          case if active then fixed else broken of
            Returns n -> do
              erException result `shouldBe` Nothing
              returned result `shouldBe` Just n
            Fails -> erException result `shouldSatisfy` isJust
            FailsWith text -> fmap show (erException result) `shouldSatisfy` maybe False (text `isInfixOf`)
