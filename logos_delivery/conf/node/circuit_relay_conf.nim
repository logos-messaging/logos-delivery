## Circuit relay v2: the relays of a node behind NAT, and the hop server for its peers.

{.push raises: [].}

import results

const
  DefaultCircuitRelayMaxRelays* = 2
  DefaultCircuitRelayHop* = true
  DefaultCircuitRelayReservationTtlSec* = 3600'u32
  MinCircuitRelayReservationTtlSec = 90'u32
    ## A libp2p client refuses 60 s or less, and it renews 30 s before the end.
  MaxCircuitRelayReservationTtlSec = 86400'u32
  DefaultCircuitRelayLimitDurationSec* = 120'u32
  DefaultCircuitRelayLimitDataBytes* = 262144'u64
    ## One circuit carries a 150 KiB Waku message with its framing.
  DefaultCircuitRelayMaxCircuits* = 128
  DefaultCircuitRelayMaxCircuitsPerPeer* = 16
  MaxCircuitLimit* = high(int) div 2

type CircuitRelayHopConf* = object
  enabled*: bool = DefaultCircuitRelayHop ## Only a relay node serves hop.
  reservationTtlSec*: uint32 = DefaultCircuitRelayReservationTtlSec
  limitDurationSec*: uint32 = DefaultCircuitRelayLimitDurationSec
  limitDataBytes*: uint64 = DefaultCircuitRelayLimitDataBytes
  maxCircuits*: int = DefaultCircuitRelayMaxCircuits
  maxCircuitsPerPeer*: Opt[int] ## Unset: 16, or `maxCircuits` if that is less.

func circuitsPerPeer*(self: CircuitRelayHopConf): int =
  return self.maxCircuitsPerPeer.get(
    min(DefaultCircuitRelayMaxCircuitsPerPeer, self.maxCircuits)
  )

func validate*(self: CircuitRelayHopConf): Result[void, string] =
  if self.reservationTtlSec < MinCircuitRelayReservationTtlSec or
      self.reservationTtlSec > MaxCircuitRelayReservationTtlSec:
    return err(
      "circuit-relay-reservation-ttl must be between " &
        $MinCircuitRelayReservationTtlSec & " and " & $MaxCircuitRelayReservationTtlSec &
        " seconds"
    )
  if self.limitDurationSec == 0:
    return err("circuit-relay-limit-duration must be greater than 0")
  if self.limitDataBytes == 0:
    return err("circuit-relay-limit-data must be greater than 0")
  if self.maxCircuits <= 0 or self.maxCircuits > MaxCircuitLimit:
    return err("circuit-relay-max-circuits must be between 1 and " & $MaxCircuitLimit)
  let perPeer = self.circuitsPerPeer()
  if perPeer <= 0 or perPeer > MaxCircuitLimit:
    return err(
      "circuit-relay-max-circuits-per-peer must be between 1 and " & $MaxCircuitLimit
    )
  if perPeer > self.maxCircuits:
    return err(
      "circuit-relay-max-circuits-per-peer cannot exceed circuit-relay-max-circuits"
    )
  return ok()

{.pop.}
