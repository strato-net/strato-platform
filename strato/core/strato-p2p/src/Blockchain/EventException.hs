module Blockchain.EventException
  ( EventException (..),
  )
where

import Blockchain.Data.Wire
import Control.Exception.Lifted

data EventException
  = PeerDisconnected
  | -- | The peer said why it hung up (TooManyPeers, UselessPeer, ...).
    RemoteDisconnect TerminationReason
  | PeerNonResponsive
  | CurrentlyTooManyPeers
  | -- | A short description of the message; a whole one can be megabytes.
    EventBeforeHandshake String
  | WrongGenesisBlock
  | NetworkIDMismatch
  | NoPeerPubKey
  | NoPeerCertificate
  | SelfConnection
  deriving (Show)

instance Exception EventException
