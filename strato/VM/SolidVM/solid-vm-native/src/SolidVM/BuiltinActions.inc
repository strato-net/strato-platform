      \case
        "sha256" -> bytesUnary (EMIT_BEGIN Metered.sha256 EMIT_END)
        "bls12381DecompressG1" -> bytesUnary (EMIT_BEGIN Crypto.decompressG1 EMIT_END)
        "bls12381DecompressG2" -> bytesUnary (EMIT_BEGIN Crypto.decompressG2 EMIT_END)
        "bls12381G1Add" -> bytesUnary (EMIT_BEGIN Crypto.bls12381G1Add EMIT_END)
        "bls12381G1Msm" -> bytesUnary (EMIT_BEGIN Crypto.bls12381G1Msm EMIT_END)
        "bls12381HashToCurveG2" -> Just (pure (SomeFunction (SigCons TBytes (SigCons TBytes (SigNil TBytes))) (EMIT_BEGIN Crypto.hashToCurveG2 EMIT_END)))
        "bls12381Pairing" -> Just (pure (SomeFunction (SigCons TBytes (SigNil TBool)) (EMIT_BEGIN Crypto.bls12381Pairing EMIT_END)))
        "poseidon2Compress" -> Just (pure (SomeFunction (SigCons TInt (SigCons TInt (SigNil TInt))) (EMIT_BEGIN Crypto.poseidon2Compress EMIT_END)))
        "modExp" -> Just (pure (SomeFunction (SigCons TInt (SigCons TInt (SigCons TInt (SigNil TInt)))) (EMIT_BEGIN Crypto.modExp EMIT_END)))
        "ecAdd" -> Just (pure (SomeFunction (SigCons TInt (SigCons TInt (SigCons TInt (SigCons TInt (SigNil point))))) (EMIT_BEGIN (\a b c d -> Builtins.ecPoint <$> Crypto.ecAdd a b c d) EMIT_END)))
        "ecMul" -> Just (pure (SomeFunction (SigCons TInt (SigCons TInt (SigCons TInt (SigNil point)))) (EMIT_BEGIN (\a b c -> Builtins.ecPoint <$> Crypto.ecMul a b c) EMIT_END)))
        "ecPairing" -> Just (pure (SomeFunction (SigCons (TArr TUInt) (SigNil TBool)) (EMIT_BEGIN Builtins.ecPairing EMIT_END)))
        "ecrecover" -> Just recoverCall
        "addmod" -> Just (pure (SomeFunction (SigCons TInt (SigCons TInt (SigCons TInt (SigNil TInt)))) (EMIT_BEGIN Builtins.addmodValue EMIT_END)))
        "mulmod" -> Just (pure (SomeFunction (SigCons TInt (SigCons TInt (SigCons TInt (SigNil TInt)))) (EMIT_BEGIN Builtins.mulmodValue EMIT_END)))
        "byte" -> Just (pure (SomeFunction (SigCons TInt (SigNil TInt)) (EMIT_BEGIN Metered.byte EMIT_END)))
        "string" -> Just stringCall
        "decimal" -> Just (conversion TDecimal decimalCast)
        "int" -> Just (conversion TInt integerCast)
        "address" -> Just (conversion TAddr addressCast)
        "abi.encode" -> Just (abiCall False)
        "abi.encodePacked" -> Just (abiCall True)
        "selfdestruct" -> Just (conversion TBool destroyCast)
        "create" -> Just (pure (SomeFunction (SigCons TStr (SigCons TStr (SigCons TVariadic (SigNil TAddr)))) (EMIT_BEGIN Builtins.createValue EMIT_END)))
        "create2" -> Just createSaltedCall
        _ -> Nothing
